#!/usr/bin/env python3
"""Minimal Maildir watcher: print DIRTY/EMPTY when inbox state changes."""
import ctypes
import os
import select
import struct
import sys

IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_CLOSE_WRITE = 0x00000008
IN_ATTRIB = 0x00000004
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_IGNORED = 0x00008000
IN_Q_OVERFLOW = 0x00004000
IN_ONLYDIR = 0x01000000
MASK = (IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO |
        IN_CLOSE_WRITE | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR)

try:
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    libc.inotify_init1.argtypes = [ctypes.c_int]
    libc.inotify_init1.restype = ctypes.c_int
    libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
    libc.inotify_add_watch.restype = ctypes.c_int
except OSError as exc:
    print("mimail-watch: inotify unavailable: %s" % exc, file=sys.stderr)
    sys.exit(2)


def has_file(directory):
    try:
        with os.scandir(directory) as entries:
            for entry in entries:
                if entry.name not in (".", "..") and entry.is_file(follow_symlinks=False):
                    return True
    except OSError:
        pass
    return False


def any_file(roots):
    for root in roots:
        if has_file(os.path.join(root, "new")) or has_file(os.path.join(root, "cur")):
            return True
    return False


def emit(value):
    print("DIRTY" if value else "EMPTY", flush=True)


def main():
    roots = sys.argv[1:]
    if not roots:
        print("usage: mimail-watch inbox...", file=sys.stderr)
        return 2
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if fd < 0:
        print("mimail-watch: inotify_init1: %s" % os.strerror(ctypes.get_errno()), file=sys.stderr)
        return 2
    watches = 0
    for root in roots:
        for folder in ("new", "cur"):
            path = os.path.join(root, folder)
            if not os.path.isdir(path):
                continue
            if libc.inotify_add_watch(fd, os.fsencode(path), MASK) >= 0:
                watches += 1
    if watches == 0:
        print("mimail-watch: no inbox Maildir directories could be watched", file=sys.stderr)
        return 2

    last = any_file(roots)
    emit(last)
    while True:
        ready, _, _ = select.select([fd], [], [])
        if not ready:
            continue
        try:
            data = os.read(fd, 16384)
        except BlockingIOError:
            continue
        offset = 0
        overflow = False
        while offset + 16 <= len(data):
            wd, mask, cookie, size = struct.unpack_from("iIII", data, offset)
            offset += 16 + size
            if mask & IN_Q_OVERFLOW:
                overflow = True
            if mask & IN_IGNORED:
                print("mimail-watch: inbox watch was removed", file=sys.stderr)
                return 3
        now = True if overflow else any_file(roots)
        if now != last:
            emit(now)
            last = now


if __name__ == "__main__":
    sys.exit(main())
