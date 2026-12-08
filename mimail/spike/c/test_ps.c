#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include "ps_runtime.h"

static int host_calls = 0;

static long host(void *ctx, const char *name, const char *args, char *out, size_t cap) {
    (void)ctx; (void)args;
    host_calls++;
    const char *json = "{\"ok\":true}";
    if (strcmp(name, "mail.getThread") == 0) {
        json = "{\"id\":\"sarah-contract\",\"messages\":3}";
    } else if (strcmp(name, "mail.draftReply") == 0) {
        json = "{\"id\":18,\"status\":\"draft\"}";
    } else if (strcmp(name, "mail.label") == 0) {
        json = "{\"ok\":true,\"label\":\"oss\"}";
    } else if (strcmp(name, "mail.archive") == 0) {
        json = "{\"ok\":true,\"archived\":1}";
    }
    size_t n = strlen(json);
    if (n > cap) return -2;
    memcpy(out, json, n);
    return (long)n;
}

static int run(const char *label, const char *source, const char *input, int with_host, unsigned mode) {
    char out[1 << 20];
    long n = ps_run(source, input, with_host ? host : NULL, NULL, mode, out, sizeof(out) - 1);
    if (n < 0) {
        fprintf(stderr, "%s: ps_run failed: %ld\n", label, n);
        return 1;
    }
    out[n] = 0;
    printf("%s: %s\n", label, out);
    if (strstr(out, "\"ok\":true") == NULL) return 1;
    return 0;
}

int main(void) {
    if (ps_abi_version() != 1) {
        fprintf(stderr, "unexpected ABI version\n");
        return 1;
    }
    int bad = 0;
    bad |= run("stored-rule-no-host",
        "const m = input;"
        "if (m.subject === 'Deploy failed') return { priority: 'low', labels: ['ops'] };"
        "return null;",
        "{\"subject\":\"Deploy failed\"}", 0, 1);
    bad |= run("code-mode",
        "const t = await mail.getThread('sarah-contract');"
        "const d = await mail.draftReply(t.id, { body: 'ok' });"
        "return { thread: t.id, draftId: d.id, messages: t.messages };",
        "{}", 1, 0);
    bad |= run("stored-rule-same-api",
        "const m = input;"
        "await mail.label(m.id, ['oss']);"
        "await mail.archive(m.id);"
        "return { priority: 'low' };",
        "{\"id\":\"msg-1\"}", 1, 1);
    {
        char tiny[4];
        long n = ps_run("return 1;", "{}", NULL, NULL, 1, tiny, sizeof(tiny));
        if (n != -2) {
            fprintf(stderr, "expected -2 for a too-small output buffer, got %ld\n", n);
            bad = 1;
        } else {
            printf("small-buffer: ps_run returned -2 as expected\n");
        }
    }
    printf("host_calls=%d\n", host_calls);
    return bad;
}
