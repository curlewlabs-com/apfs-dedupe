/*
 * Test-only: what test/test_prefilter.sh and test/test.sh need of a file
 * system that the shell has no command for.
 *
 *   fs_probe list DIR             each entry of DIR as the engine's bulk.c
 *                                 decodes it, one line per entry:
 *                                 NAME TYPE DEV NLINK SIZE CLONEID REFCNT MOUNTED
 *                                 tab-separated, "-" for what was not reported
 *   fs_probe truncate FILE SIZE   make FILE SIZE bytes long (truncate(2))
 *   fs_probe punch FILE OFF LEN   deallocate LEN bytes at OFF (F_PUNCHHOLE)
 *   fs_probe mmap-write FILE OFF  change the byte at OFF through a shared
 *                                 mapping, and flush it
 *
 * make test-build builds it from the engine's sources with the sanitizers.
 * TYPE is file, dir, other or unknown.
 */
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "bulk.h"
#include "memory.h"

static int list(const char *dir) {
    unsigned char *buf = alloc_array(BULK_BUFFER, 1);
    struct listing l = {0};
    int error = list_dir(dir, buf, &l);
    if (error != 0) {
        fprintf(stderr, "fs_probe: cannot list %s: %s\n", dir, strerror(error));
        return 1;
    }
    for (size_t i = 0; i < l.count; i++) {
        const struct entry *e = &l.entries[i];
        const char *type = e->objtype == ENTRY_FILE      ? "file"
                           : e->objtype == ENTRY_DIR     ? "dir"
                           : e->objtype == ENTRY_UNKNOWN ? "unknown"
                                                         : "other";
        printf("%s\t%s\t%" PRId32 "\t%" PRIu32 "\t%" PRId64 "\t", entry_name(&l, e), type, e->dev,
               e->nlink, e->size);
        if (e->has_clone_id) {
            printf("%" PRIu64 "\t", e->clone_id);
        } else {
            fputs("-\t", stdout);
        }
        if (e->has_clone_refcnt) {
            printf("%" PRIu32 "\t", e->clone_refcnt);
        } else {
            fputs("-\t", stdout);
        }
        printf("%s\n", e->mounted_on ? "mounted" : "-");
    }
    free_listing(&l);
    free(buf);
    return 0;
}

static int punch(const char *path, off_t offset, off_t length) {
    int fd = open(path, O_RDWR);
    fpunchhole_t p = {.fp_offset = offset, .fp_length = length};
    if (fd < 0 || fcntl(fd, F_PUNCHHOLE, &p) != 0) {
        fprintf(stderr, "fs_probe: cannot punch %s: %s\n", path, strerror(errno));
        return 1;
    }
    close(fd);
    return 0;
}

static int mmap_write(const char *path, off_t offset) {
    int fd = open(path, O_RDWR);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0 || offset < 0 || offset >= st.st_size) {
        fprintf(stderr, "fs_probe: cannot map %s\n", path);
        return 1;
    }
    unsigned char *m = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        fprintf(stderr, "fs_probe: cannot map %s: %s\n", path, strerror(errno));
        return 1;
    }
    m[offset] = (unsigned char)(m[offset] + 1);
    if (msync(m, (size_t)st.st_size, MS_SYNC) != 0) {
        fprintf(stderr, "fs_probe: cannot flush %s: %s\n", path, strerror(errno));
        return 1;
    }
    munmap(m, (size_t)st.st_size);
    close(fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "list") == 0) {
        return list(argv[2]);
    }
    if (argc == 4 && strcmp(argv[1], "truncate") == 0) {
        if (truncate(argv[2], strtoll(argv[3], NULL, 10)) != 0) {
            fprintf(stderr, "fs_probe: cannot truncate %s: %s\n", argv[2], strerror(errno));
            return 1;
        }
        return 0;
    }
    if (argc == 5 && strcmp(argv[1], "punch") == 0) {
        return punch(argv[2], strtoll(argv[3], NULL, 10), strtoll(argv[4], NULL, 10));
    }
    if (argc == 4 && strcmp(argv[1], "mmap-write") == 0) {
        return mmap_write(argv[2], strtoll(argv[3], NULL, 10));
    }
    fputs("usage: fs_probe list DIR | truncate FILE SIZE | punch FILE OFFSET LENGTH | "
          "mmap-write FILE OFFSET\n",
          stderr);
    return 2;
}
