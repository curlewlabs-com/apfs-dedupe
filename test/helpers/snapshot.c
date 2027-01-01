/*
 * Test-only: snapshot DIR writes one line for each entry under DIR, in name
 * order, depth first, with everything an apply could change about it and
 * nothing that differs between two runs on two identical trees: its path
 * under DIR, type, mode, owner, group, flags, link count, size, a file's
 * modification and creation times, extended attributes and their values,
 * ACL, a hash of its bytes, and which other files it shares all its storage
 * with. test/test_apply_trees.sh compares the snapshot of a tree the engine
 * applied with the one it expects; make test-build builds it from the
 * engine's sources with the sanitizers.
 *
 * Sharing is a label: files whose whole extent maps are the same, on the
 * same device, get the same "sN", numbered in the order the first of them
 * appears; a file sharing with nothing, or whose map cannot be read, gets
 * "-". Left out, since they differ between two runs on two identical trees:
 * inode numbers; change times; access times, which an apply's reads set to
 * the time of its run; a directory's times, which each swap in it sets; and
 * a symlink's, which no test can set and an apply never changes.
 */
#include <dirent.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "inspect.h"
#include "memory.h"
#include "quote.h"

struct entry {
    char *path;
    struct stat st;
    struct inspection in;
    int share;
};

static struct entry *entries;
static size_t entry_count;

static int compare_names(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

static void walk(const char *dir) {
    DIR *d = opendir(dir);
    if (d == NULL) {
        perror(dir);
        exit(1);
    }
    char **names = NULL;
    size_t count = 0;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0) {
            names = grow_array(names, count + 1, sizeof *names);
            names[count++] = strdup(e->d_name);
        }
    }
    closedir(d);
    qsort(names, count, sizeof *names, compare_names);
    for (size_t i = 0; i < count; i++) {
        size_t len = strlen(dir) + 1 + strlen(names[i]) + 1;
        char *path = alloc_array(len, 1);
        snprintf(path, len, "%s/%s", dir, names[i]);
        entries = grow_array(entries, entry_count + 1, sizeof *entries);
        struct entry *en = &entries[entry_count++];
        *en = (struct entry){.path = path};
        if (lstat(path, &en->st) != 0) {
            perror(path);
            exit(1);
        }
        if (S_ISREG(en->st.st_mode)) {
            inspect(&(struct path){path, strlen(path)}, &en->in);
        }
        if (S_ISDIR(en->st.st_mode)) {
            walk(path);
        }
        free(names[i]);
    }
    free(names);
}

static uint64_t fnv(uint64_t h, const unsigned char *p, size_t n) {
    for (size_t i = 0; i < n; i++) {
        h = (h ^ p[i]) * UINT64_C(1099511628211);
    }
    return h;
}

static void print_content(const char *path) {
    FILE *f = fopen(path, "rb");
    if (f == NULL) {
        fputs(" content=unreadable", stdout);
        return;
    }
    uint64_t h = UINT64_C(14695981039346656037);
    unsigned char buf[65536];
    size_t got;
    while ((got = fread(buf, 1, sizeof buf, f)) > 0) {
        h = fnv(h, buf, got);
    }
    fclose(f);
    printf(" content=%016" PRIx64, h);
}

static void print_xattrs(const char *path) {
    ssize_t size = listxattr(path, NULL, 0, XATTR_NOFOLLOW);
    if (size <= 0) {
        return;
    }
    char *names = alloc_array((size_t)size, 1);
    size = listxattr(path, names, (size_t)size, XATTR_NOFOLLOW);
    char **list = NULL;
    size_t count = 0;
    for (char *n = names; n < names + size; n += strlen(n) + 1) {
        list = grow_array(list, count + 1, sizeof *list);
        list[count++] = n;
    }
    qsort(list, count, sizeof *list, compare_names);
    for (size_t i = 0; i < count; i++) {
        ssize_t len = getxattr(path, list[i], NULL, 0, 0, XATTR_NOFOLLOW);
        unsigned char *value = alloc_array(len > 0 ? (size_t)len : 1, 1);
        len = getxattr(path, list[i], value, len > 0 ? (size_t)len : 0, 0, XATTR_NOFOLLOW);
        printf(" xattr:%s=%016" PRIx64, list[i],
               fnv(UINT64_C(14695981039346656037), value, len > 0 ? (size_t)len : 0));
        free(value);
    }
    free(list);
    free(names);
}

static void print_acl(const char *path) {
    acl_t acl = acl_get_link_np(path, ACL_TYPE_EXTENDED);
    if (acl == NULL) {
        return;
    }
    char *text = acl_to_text(acl, NULL);
    fputs(" acl=", stdout);
    for (char *c = text; c != NULL && *c != '\0'; c++) {
        putchar(*c == '\n' ? ';' : *c);
    }
    acl_free(text);
    acl_free(acl);
}

static void print_time(const char *what, struct timespec t) {
    printf(" %s=%ld.%09ld", what, (long)t.tv_sec, t.tv_nsec);
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fputs("usage: snapshot DIR\n", stderr);
        return 2;
    }
    walk(argv[1]);
    int shares = 0;
    for (size_t i = 0; i < entry_count; i++) {
        struct entry *en = &entries[i];
        for (size_t k = 0; en->in.mapped && k < i && en->share == 0; k++) {
            if (same_extents(&en->in, &entries[k].in)) {
                if (entries[k].share == 0) {
                    entries[k].share = ++shares;
                }
                en->share = entries[k].share;
            }
        }
    }
    size_t base = strlen(argv[1]) + 1;
    for (size_t i = 0; i < entry_count; i++) {
        const struct entry *en = &entries[i];
        const struct stat *st = &en->st;
        /* Between single quotes, so a path holding a space reads as one. */
        putchar('\'');
        print_path(stdout, en->path + base, strlen(en->path + base));
        putchar('\'');
        char type = S_ISREG(st->st_mode)   ? 'f'
                    : S_ISDIR(st->st_mode) ? 'd'
                    : S_ISLNK(st->st_mode) ? 'l'
                                           : '?';
        printf(" %c mode=%o uid=%u gid=%u flags=%x links=%u size=%" PRId64, type,
               (unsigned)(st->st_mode & 07777), st->st_uid, st->st_gid, st->st_flags,
               (unsigned)st->st_nlink, (int64_t)st->st_size);
        if (type == 'f') {
            print_time("mtime", st->st_mtimespec);
            print_time("birth", st->st_birthtimespec);
        }
        print_xattrs(en->path);
        print_acl(en->path);
        if (type == 'f') {
            print_content(en->path);
            if (en->share != 0) {
                printf(" share=s%d", en->share);
            } else {
                fputs(" share=-", stdout);
            }
        }
        putchar('\n');
    }
    return 0;
}
