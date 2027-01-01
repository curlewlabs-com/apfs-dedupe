/*
 * Test-only: fileops OPERATION ARG... runs one of the engine's file
 * operations (src/file_ops.c, src/protect.c, src/inspect.c) and writes its
 * result on one line: "ok" with what it found, or "fail" and the failure as
 * the engine would print it. test/test_file_ops.sh runs it, to reach each
 * operation's edge cases before an apply calls them, which an apply on real
 * files reaches only some of, and test/test.sh runs shares and extents on
 * the files its apply cases make; make test-build builds it from the engine's
 * sources with the sanitizers. Each directory or file argument is opened by
 * path first, as the apply opens them before it calls the operation.
 *
 *   parent PATH                   the parent directory open_parent_dir
 *                                 opens, by device and inode
 *   open DIR NAME                 open_in, read-only
 *   clone CANONICAL DIR NAME      open_canonical, then clone_into
 *   metadata SRC DST              copy_metadata, and "times denied" when
 *                                 the creation time was refused
 *   exchange DIR NAME DIR2 NAME2  exchange
 *   same A B                      same_content
 *   id DIR NAME                   file_id_at
 *   protection FILE               fd_protection on FILE opened read-only
 *   shares A B                    whether two inspections share every extent
 *   extents FILE                  how many extents the inspection mapped, or
 *                                 "unmapped"
 */
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "failure.h"
#include "file_ops.h"
#include "inspect.h"
#include "path.h"
#include "protect.h"

static struct path path_of(const char *s) { return (struct path){s, strlen(s)}; }

static int open_dir(const char *path) {
    int fd = open(path, O_RDONLY | O_DIRECTORY);
    if (fd < 0) {
        perror(path);
    }
    return fd;
}

static int result(bool ok, const struct failure *f) {
    if (!ok) {
        fputs("fail ", stdout);
        print_failure(stdout, f, NULL);
        putchar('\n');
        return 0;
    }
    puts("ok");
    return 0;
}

int main(int argc, char **argv) {
    const char *op = argc > 1 ? argv[1] : "";
    struct failure f = {0};
    if (strcmp(op, "parent") == 0 && argc == 3) {
        int fd;
        struct path p = path_of(argv[2]);
        if (!open_parent_dir(&p, &fd, &f)) {
            return result(false, &f);
        }
        struct stat st;
        if (fstat(fd, &st) != 0) {
            f = failure_of(errno);
            return result(false, &f);
        }
        printf("ok %" PRId32 " %" PRIu64 "\n", st.st_dev, (uint64_t)st.st_ino);
        return 0;
    }
    if (strcmp(op, "open") == 0 && argc == 4) {
        int dir = open_dir(argv[2]), fd;
        return dir < 0 ? 1 : result(open_in(dir, argv[3], O_RDONLY, &fd, &f), &f);
    }
    if (strcmp(op, "clone") == 0 && argc == 5) {
        int dir = open_dir(argv[3]), fd;
        struct path canonical = path_of(argv[2]);
        return dir < 0
                   ? 1
                   : result(open_canonical(&canonical, &fd, &f) && clone_into(fd, dir, argv[4], &f),
                            &f);
    }
    if (strcmp(op, "metadata") == 0 && argc == 4) {
        int src = open(argv[2], O_RDONLY), dst = open(argv[3], O_RDWR);
        if (src < 0 || dst < 0) {
            perror("open");
            return 1;
        }
        bool denied;
        bool ok = copy_metadata(src, dst, &denied, &f);
        if (!ok && denied) {
            fputs("times denied ", stdout);
        }
        return result(ok, &f);
    }
    if (strcmp(op, "exchange") == 0 && argc == 6) {
        int a = open_dir(argv[2]), b = open_dir(argv[4]);
        return a < 0 || b < 0 ? 1 : result(exchange(a, argv[3], b, argv[5], &f), &f);
    }
    if (strcmp(op, "same") == 0 && argc == 4) {
        int a = open(argv[2], O_RDONLY), b = open(argv[3], O_RDONLY);
        bool same;
        if (a < 0 || b < 0) {
            perror("open");
            return 1;
        }
        if (!same_content(a, b, &same, &f)) {
            return result(false, &f);
        }
        puts(same ? "ok same" : "ok different");
        return 0;
    }
    if (strcmp(op, "id") == 0 && argc == 4) {
        int dir = open_dir(argv[2]);
        bool present;
        struct file_id id;
        if (dir < 0) {
            return 1;
        }
        if (!file_id_at(dir, argv[3], &present, &id, &f)) {
            return result(false, &f);
        }
        if (!present) {
            puts("ok absent");
        } else {
            printf("ok %" PRIu64 " %ld.%09ld %" PRId64 "\n", (uint64_t)id.ino,
                   (long)id.mtime.tv_sec, id.mtime.tv_nsec, (int64_t)id.size);
        }
        return 0;
    }
    if (strcmp(op, "protection") == 0 && argc == 3) {
        int fd = open(argv[2], O_RDONLY | O_NOFOLLOW);
        const char *why;
        if (fd < 0) {
            perror(argv[2]);
            return 1;
        }
        if (!fd_protection(fd, &why, &f)) {
            return result(false, &f);
        }
        printf("ok %s\n", why != NULL ? why : "none");
        return 0;
    }
    if (strcmp(op, "shares") == 0 && argc == 4) {
        struct path a = path_of(argv[2]), b = path_of(argv[3]);
        struct inspection ia, ib;
        inspect(&a, &ia);
        inspect(&b, &ib);
        puts(same_extents(&ia, &ib) ? "ok shares" : "ok separate");
        return 0;
    }
    if (strcmp(op, "extents") == 0 && argc == 3) {
        struct path file = path_of(argv[2]);
        struct inspection in;
        inspect(&file, &in);
        if (in.mapped) {
            printf("ok %zu\n", in.extent_count);
        } else {
            puts("ok unmapped");
        }
        return 0;
    }
    fputs("usage: fileops OPERATION ARG... (see test/helpers/fileops.c)\n", stderr);
    return 2;
}
