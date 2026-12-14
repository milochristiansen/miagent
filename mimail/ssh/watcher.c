#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <unistd.h>

#define WATCH_MASK (IN_CREATE | IN_MOVED_TO | IN_CLOSE_WRITE | IN_DELETE | \
                    IN_MOVED_FROM | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | \
                    IN_ONLYDIR)

static int has_file(const char *dir) {
    DIR *d = opendir(dir);
    if (d == NULL) return 0;
    int found = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' &&
            (ent->d_name[1] == 0 || (ent->d_name[1] == '.' && ent->d_name[2] == 0))) {
            continue;
        }
        if (ent->d_type == DT_REG || ent->d_type == DT_UNKNOWN) {
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

static int any_file(char **roots, int nroots) {
    char path[4096];
    for (int i = 0; i < nroots; i++) {
        snprintf(path, sizeof(path), "%s/new", roots[i]);
        if (has_file(path)) return 1;
        snprintf(path, sizeof(path), "%s/cur", roots[i]);
        if (has_file(path)) return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: mimail-watch inbox...\n");
        return 2;
    }
    int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "inotify_init1: %s\n", strerror(errno));
        return 2;
    }

    char path[4096];
    int watches = 0;
    for (int i = 1; i < argc; i++) {
        snprintf(path, sizeof(path), "%s/new", argv[i]);
        if (inotify_add_watch(fd, path, WATCH_MASK) >= 0) watches++;
        snprintf(path, sizeof(path), "%s/cur", argv[i]);
        if (inotify_add_watch(fd, path, WATCH_MASK) >= 0) watches++;
    }
    if (watches == 0) {
        fprintf(stderr, "no inbox Maildir directories could be watched\n");
        close(fd);
        return 2;
    }

    int last = any_file(argv + 1, argc - 1);
    printf(last ? "DIRTY\n" : "EMPTY\n");
    fflush(stdout);

    for (;;) {
        struct pollfd pfd = {.fd = fd, .events = POLLIN};
        int rc = poll(&pfd, 1, -1);
        if (rc < 0) {
            if (errno == EINTR) continue;
            fprintf(stderr, "poll: %s\n", strerror(errno));
            close(fd);
            return 2;
        }
        if (rc == 0) continue;

        char buf[16384];
        int overflow = 0;
        for (;;) {
            ssize_t n = read(fd, buf, sizeof(buf));
            if (n <= 0) {
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                if (n < 0) {
                    fprintf(stderr, "read: %s\n", strerror(errno));
                    close(fd);
                    return 2;
                }
                break;
            }
            for (ssize_t off = 0; off < n; ) {
                struct inotify_event *ev = (struct inotify_event *)(buf + off);
                if (ev->mask & IN_Q_OVERFLOW) overflow = 1;
                if (ev->mask & IN_IGNORED) {
                    fprintf(stderr, "inbox watch was removed\n");
                    close(fd);
                    return 3;
                }
                off += (ssize_t)sizeof(*ev) + (ssize_t)ev->len;
            }
        }
        int now = overflow ? 1 : any_file(argv + 1, argc - 1);
        if (now != last) {
            printf(now ? "DIRTY\n" : "EMPTY\n");
            fflush(stdout);
            last = now;
        }
    }
}
