#include <stdlib.h>
/* Small libcurl shim for streaming Server-Sent Events. The Odin harness wants
 * the HTTP body delivered chunk by chunk as it arrives; binding libcurl's
 * variadic setopt from Odin is unnecessarily fragile, so this one function
 * does it in C. */
#include <curl/curl.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

typedef size_t (*mi_http_write_fn)(void *userdata, const char *data, size_t len);

typedef struct {
    mi_http_write_fn fn;
    void *userdata;
    long status;
    char *errbuf;
    size_t errcap;
    size_t errlen;
    int aborted;
    volatile int *cancel;
    /* Retry-After from the final response headers, when the caller asked for
     * it. The harness needs this to back off for the window the server named
     * instead of guessing; it is not visible in the response body. */
    char *retry_after;
    size_t retry_after_cap;
} mi_http_ctx;

static int mi_http_progress_cb(void *ud, curl_off_t dltotal, curl_off_t dlnow,
                               curl_off_t ultotal, curl_off_t ulnow) {
    (void)dltotal; (void)dlnow; (void)ultotal; (void)ulnow;
    mi_http_ctx *ctx = (mi_http_ctx *)ud;
    return (ctx->cancel != NULL && *ctx->cancel) ? 1 : 0;
}

static size_t mi_http_header_cb(char *buf, size_t size, size_t nmemb, void *ud) {
    mi_http_ctx *ctx = (mi_http_ctx *)ud;
    size_t len = size * nmemb;
    /* A status line looks like "HTTP/1.1 200 OK". Interim 1xx responses are
     * followed by another status line; the last one wins. */
    if (len >= 5 && strncmp(buf, "HTTP/", 5) == 0) {
        const char *p = buf;
        while (p < buf + len && *p != ' ') p++;
        if (p < buf + len) {
            ctx->status = strtol(p + 1, NULL, 10);
        }
        /* A new status line begins a new response: a Retry-After left over
         * from an interim response must not outlive it. */
        if (ctx->retry_after != NULL && ctx->retry_after_cap > 0) {
            ctx->retry_after[0] = 0;
        }
        return len;
    }
    if (ctx->retry_after != NULL && ctx->retry_after_cap > 0) {
        const char *colon = memchr(buf, ':', len);
        if (colon != NULL && (size_t)(colon - buf) == 11 &&
            strncasecmp(buf, "Retry-After", 11) == 0) {
            const char *v = colon + 1;
            const char *end = buf + len;
            while (v < end && (*v == ' ' || *v == '\t')) v++;
            while (end > v && (end[-1] == '\r' || end[-1] == '\n' ||
                               end[-1] == ' ' || end[-1] == '\t')) {
                end--;
            }
            size_t vlen = (size_t)(end - v);
            if (vlen >= ctx->retry_after_cap) vlen = ctx->retry_after_cap - 1;
            memcpy(ctx->retry_after, v, vlen);
            ctx->retry_after[vlen] = 0;
        }
    }
    return len;
}

static int mi_http_append_err(mi_http_ctx *ctx, const char *data, size_t len) {
    if (ctx->errcap == 0 || ctx->errlen + 1 >= ctx->errcap) return 0;
    size_t room = ctx->errcap - ctx->errlen - 1;
    if (len > room) len = room;
    memcpy(ctx->errbuf + ctx->errlen, data, len);
    ctx->errlen += len;
    ctx->errbuf[ctx->errlen] = 0;
    return 1;
}

static size_t mi_http_write_cb(char *buf, size_t size, size_t nmemb, void *ud) {
    mi_http_ctx *ctx = (mi_http_ctx *)ud;
    size_t len = size * nmemb;
    if (ctx->status >= 400 || ctx->status == 0) {
        mi_http_append_err(ctx, buf, len);
        return len;
    }
    size_t n = ctx->fn ? ctx->fn(ctx->userdata, buf, len) : len;
    if (n != len) {
        ctx->aborted = 1;
        return 0;
    }
    return len;
}

static pthread_once_t mi_curl_once = PTHREAD_ONCE_INIT;

static void mi_curl_global_init(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
}

static int mi_http_post_stream_internal(const char *url, const char *auth_header,
                                        const char *auth_value,
                                        const char *const *extra_headers,
                                        int extra_count,
                                        const char *user_agent,
                                        const char *body, size_t body_len,
                                        const char *accept,
                                        mi_http_write_fn fn, void *userdata,
                                        char *errbuf, size_t errcap, volatile int *cancel,
                                        char *retry_after, size_t retry_after_cap) {
    pthread_once(&mi_curl_once, mi_curl_global_init);

    mi_http_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.fn = fn;
    ctx.userdata = userdata;
    ctx.errbuf = errbuf;
    ctx.errcap = errcap;
    ctx.cancel = cancel;
    ctx.retry_after = retry_after;
    ctx.retry_after_cap = retry_after_cap;
    if (errcap > 0) errbuf[0] = 0;
    if (retry_after != NULL && retry_after_cap > 0) retry_after[0] = 0;

    CURL *curl = curl_easy_init();
    if (!curl) {
        snprintf(errbuf, errcap, "could not initialize libcurl");
        return -1;
    }

    struct curl_slist *headers = NULL;
    if (extra_headers != NULL) {
        /* The caller assembled the complete header list (Content-Type, Accept,
           auth, provider headers). */
        for (int i = 0; i < extra_count; i++) {
            if (extra_headers[i] != NULL && extra_headers[i][0] != 0) {
                headers = curl_slist_append(headers, extra_headers[i]);
            }
        }
    } else {
        headers = curl_slist_append(headers, "Content-Type: application/json");
        char accept_header[256];
        snprintf(accept_header, sizeof(accept_header), "Accept: %s",
                 (accept != NULL && accept[0] != 0) ? accept : "application/json");
        headers = curl_slist_append(headers, accept_header);
        if (auth_header != NULL && auth_header[0] != 0 && auth_value != NULL && auth_value[0] != 0) {
            char auth[4096];
            if (strcmp(auth_header, "Authorization") == 0) {
                snprintf(auth, sizeof(auth), "Authorization: Bearer %s", auth_value);
            } else {
                snprintf(auth, sizeof(auth), "%s: %s", auth_header, auth_value);
            }
            headers = curl_slist_append(headers, auth);
        }
    }

    char curl_error[CURL_ERROR_SIZE];
    curl_error[0] = 0;

    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_POST, 1L);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, mi_http_write_cb);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &ctx);
    curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, mi_http_header_cb);
    curl_easy_setopt(curl, CURLOPT_HEADERDATA, &ctx);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 30L);
    /* The CLI abandons a model call that produces no output for two minutes.
     * Low-speed detection is the closest libcurl equivalent for a streaming
     * response; lifecycle bytes that keep the socket warm do not count much
     * toward the one-byte-per-second floor. */
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, 120L);
    curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "");
    curl_easy_setopt(curl, CURLOPT_USERAGENT,
                     (user_agent != NULL && user_agent[0] != 0) ? user_agent
                                                                : "MiAgentDesktop/0.1");
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, curl_error);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, mi_http_progress_cb);
    curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &ctx);

    CURLcode rc = curl_easy_perform(curl);

    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);

    if (ctx.aborted || (cancel != NULL && *cancel)) {
        snprintf(errbuf, errcap, "request cancelled");
        return -2;
    }
    if (rc != CURLE_OK) {
        if (ctx.errlen > 0) {
            /* Keep the server's body if we got one; append curl's reason. */
            size_t used = strlen(errbuf);
            snprintf(errbuf + used, errcap - used, " (%s)", curl_error[0] ? curl_error : curl_easy_strerror(rc));
        } else {
            snprintf(errbuf, errcap, "%s", curl_error[0] ? curl_error : curl_easy_strerror(rc));
        }
        return -1;
    }
    if (status >= 400) {
        if (ctx.errlen == 0) snprintf(errbuf, errcap, "HTTP %ld", status);
        return (int)status;
    }
    return 0;
}

int mi_http_post_stream(const char *url, const char *api_key, const char *body,
                        size_t body_len, const char *accept,
                        mi_http_write_fn fn, void *userdata,
                        char *errbuf, size_t errcap, volatile int *cancel) {
    return mi_http_post_stream_internal(url, "Authorization", api_key, NULL, 0, NULL,
                                        body, body_len, accept, fn, userdata,
                                        errbuf, errcap, cancel, NULL, 0);
}

int mi_http_post_stream_header(const char *url, const char *header_name,
                               const char *header_value, const char *body,
                               size_t body_len, const char *accept,
                               mi_http_write_fn fn, void *userdata,
                               char *errbuf, size_t errcap, volatile int *cancel) {
    return mi_http_post_stream_internal(url, header_name, header_value, NULL, 0, NULL,
                                        body, body_len, accept, fn, userdata,
                                        errbuf, errcap, cancel, NULL, 0);
}

/* POST with a complete caller-supplied header list and User-Agent. */
int mi_http_post_stream_headers(const char *url, const char *const *extra_headers,
                                int header_count, const char *user_agent,
                                const char *body, size_t body_len,
                                mi_http_write_fn fn, void *userdata,
                                char *errbuf, size_t errcap, volatile int *cancel) {
    return mi_http_post_stream_internal(url, NULL, NULL, extra_headers, header_count,
                                        user_agent, body, body_len, NULL, fn, userdata,
                                        errbuf, errcap, cancel, NULL, 0);
}

/* Same as mi_http_post_stream_headers, but also reports the final response's
 * Retry-After header into retry_after (empty when the server sent none). Rate
 * limited responses name the window to wait; the caller backs off for exactly
 * that long instead of guessing. */
int mi_http_post_stream_headers_retry(const char *url, const char *const *extra_headers,
                                      int header_count, const char *user_agent,
                                      const char *body, size_t body_len,
                                      mi_http_write_fn fn, void *userdata,
                                      char *errbuf, size_t errcap, volatile int *cancel,
                                      char *retry_after, size_t retry_after_cap) {
    return mi_http_post_stream_internal(url, NULL, NULL, extra_headers, header_count,
                                        user_agent, body, body_len, NULL, fn, userdata,
                                        errbuf, errcap, cancel, retry_after, retry_after_cap);
}

/* Buffered GET for small JSON documents such as the endpoint's /models list.
 * The caller provides the output buffer; the response is NUL-terminated. */
typedef struct {
    char *out;
    size_t cap;
    size_t len;
} mi_http_buf;

static size_t mi_http_buf_write(char *buf, size_t size, size_t nmemb, void *ud) {
    mi_http_buf *ctx = (mi_http_buf *)ud;
    size_t len = size * nmemb;
    if (ctx->cap == 0 || ctx->len + 1 >= ctx->cap) return len; /* truncate */
    size_t room = ctx->cap - ctx->len - 1;
    if (len > room) len = room;
    memcpy(ctx->out + ctx->len, buf, len);
    ctx->len += len;
    ctx->out[ctx->len] = 0;
    return size * nmemb;
}

static int mi_http_get_buffered_impl(const char *url, const char *api_key,
                                     const char *const *extra_headers, int extra_count,
                                     const char *user_agent,
                                     char *out, size_t outcap, size_t *outlen,
                                     char *errbuf, size_t errcap) {
    pthread_once(&mi_curl_once, mi_curl_global_init);
    if (outcap > 0) out[0] = 0;
    if (errcap > 0) errbuf[0] = 0;
    if (outlen != NULL) *outlen = 0;

    CURL *curl = curl_easy_init();
    if (!curl) {
        snprintf(errbuf, errcap, "could not initialize libcurl");
        return -1;
    }

    struct curl_slist *headers = NULL;
    if (extra_headers != NULL) {
        for (int i = 0; i < extra_count; i++) {
            if (extra_headers[i] != NULL && extra_headers[i][0] != 0) {
                headers = curl_slist_append(headers, extra_headers[i]);
            }
        }
    } else {
        headers = curl_slist_append(headers, "Accept: application/json");
        if (api_key != NULL && api_key[0] != 0) {
            char auth[4096];
            snprintf(auth, sizeof(auth), "Authorization: Bearer %s", api_key);
            headers = curl_slist_append(headers, auth);
        }
    }

    char curl_error[CURL_ERROR_SIZE];
    curl_error[0] = 0;
    mi_http_buf ctx = { out, outcap, 0 };

    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_HTTPGET, 1L);
    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, mi_http_buf_write);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &ctx);
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 30L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, 60L);
    curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "");
    curl_easy_setopt(curl, CURLOPT_USERAGENT,
                     (user_agent != NULL && user_agent[0] != 0) ? user_agent
                                                                : "MiAgentDesktop/0.1");
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, curl_error);

    CURLcode rc = curl_easy_perform(curl);
    long status = 0;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);

    if (outlen != NULL) *outlen = ctx.len;
    if (rc != CURLE_OK) {
        snprintf(errbuf, errcap, "%s", curl_error[0] ? curl_error : curl_easy_strerror(rc));
        return -1;
    }
    if (status >= 400) {
        size_t used = 0;
        if (errcap > 0) {
            used = snprintf(errbuf, errcap, "HTTP %ld", status);
            if (used < errcap - 1 && ctx.len > 0) {
                snprintf(errbuf + used, errcap - used, ": %s", out);
            }
        }
        return 1;
    }
    return 0;
}

int mi_http_get_buffered(const char *url, const char *api_key,
                         char *out, size_t outcap, size_t *outlen,
                         char *errbuf, size_t errcap) {
    return mi_http_get_buffered_impl(url, api_key, NULL, 0, NULL, out, outcap, outlen,
                                     errbuf, errcap);
}

/* Buffered GET with a complete caller-supplied header list and User-Agent. */
int mi_http_get_buffered_headers(const char *url, const char *const *extra_headers,
                                 int header_count, const char *user_agent,
                                 char *out, size_t outcap, size_t *outlen,
                                 char *errbuf, size_t errcap) {
    return mi_http_get_buffered_impl(url, NULL, extra_headers, header_count, user_agent,
                                     out, outcap, outlen, errbuf, errcap);
}

/* Kill a process and all of its descendants. Tool and schema discovery
 * processes are shell scripts that may spawn children (for example a test
 * fixture that runs `sleep`); killing only the direct child leaves the
 * grandchildren holding the stdout/stderr pipes, which makes the reader
 * threads block forever on timeout/cancel. */
#include <dirent.h>
#include <signal.h>

static int mi_proc_ppid(const char *name) {
    char path[512];
    snprintf(path, sizeof(path), "/proc/%s/stat", name);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char buf[4096];
    if (!fgets(buf, sizeof(buf), f)) {
        fclose(f);
        return -1;
    }
    fclose(f);
    /* The comm field can contain spaces and ')' characters; the last ')' is
     * the delimiter before state and ppid. */
    char *p = strrchr(buf, ')');
    if (!p) return -1;
    p++;
    char state = 0;
    int ppid = -1;
    if (sscanf(p, " %c %d", &state, &ppid) != 2) return -1;
    return ppid;
}

int mi_kill_process_tree(int pid) {
    if (pid <= 1) return -1;
    int pids[4096];
    int n = 0;
    pids[n++] = pid;
    for (int round = 0; round < 64 && n < 4096; round++) {
        int found = 0;
        DIR *d = opendir("/proc");
        if (!d) break;
        struct dirent *entry;
        while ((entry = readdir(d)) != NULL) {
            if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
            int child = atoi(entry->d_name);
            if (child <= 1 || child == pid) continue;
            int ppid = mi_proc_ppid(entry->d_name);
            if (ppid < 0) continue;
            for (int i = 0; i < n; i++) {
                if (ppid == pids[i]) {
                    int already = 0;
                    for (int j = 0; j < n; j++) {
                        if (pids[j] == child) { already = 1; break; }
                    }
                    if (!already) {
                        pids[n++] = child;
                        found = 1;
                    }
                    break;
                }
            }
            if (n >= 4096) break;
        }
        closedir(d);
        if (!found) break;
    }
    /* Children first, then the root. SIGKILL is deliberate: discovery and
     * tool cancellation must not wait on a process that ignores SIGTERM. */
    for (int i = n - 1; i >= 0; i--) kill(pids[i], SIGKILL);
    return n;
}
