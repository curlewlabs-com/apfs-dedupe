/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, gives a test
 * the moments between the engine's file-system calls and the file states and
 * failures no test can make on demand.
 *
 * Replaced: lstat, flock, readdir, fgetattrlist.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   hook, hook-on      the hook, as inject.h describes it, on lstat and
 *                      readdir. NAME is lstat's path, and "-" for readdir.
 *   dataless           paths, one per line. A successful lstat of one of them
 *                      adds SF_DATALESS to st_flags, as for a file whose
 *                      bytes a cloud provider has evicted, which only a
 *                      signed-in cloud account can make for real.
 *   flock-errno        an errno: flock fails with it.
 *   readdir-errno      an errno: readdir fails with it, returning NULL.
 *   getattrlist-reply  hex digits: fgetattrlist succeeds and fills the
 *                      caller's buffer with these bytes, not the kernel's
 *                      record, so a test can hand the engine a record no
 *                      filesystem writes.
 */
#include <dirent.h>
#include <errno.h>
#include <stdbool.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/stat.h>

#include "inject.h"

static unsigned long lstat_calls, readdir_calls;
static bool hook_running;

static int lstat_as_set(const char *path, struct stat *st) {
    if (hook_running) {
        return lstat(path, st);
    }
    unsigned long n = ++lstat_calls;
    run_hook("before", "lstat", n, path, &hook_running);
    int result = lstat(path, st);
    int saved = errno;
    if (result == 0 && state_has_line("dataless", path)) {
        st->st_flags |= SF_DATALESS;
    }
    run_hook("after", "lstat", n, path, &hook_running);
    errno = saved;
    return result;
}

static int flock_as_set(int fd, int operation) {
    long long error;
    if (state_number("flock-errno", &error)) {
        errno = (int)error;
        return -1;
    }
    return flock(fd, operation);
}

static struct dirent *readdir_as_set(DIR *dir) {
    if (hook_running) {
        return readdir(dir);
    }
    unsigned long n = ++readdir_calls;
    run_hook("before", "readdir", n, "-", &hook_running);
    long long error;
    struct dirent *entry;
    if (state_number("readdir-errno", &error)) {
        errno = (int)error;
        entry = NULL;
    } else {
        entry = readdir(dir);
    }
    int saved = errno;
    run_hook("after", "readdir", n, "-", &hook_running);
    errno = saved;
    return entry;
}

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    return -1;
}

static int fgetattrlist_as_set(int fd, void *list, void *buf, size_t size, unsigned int options) {
    char hex[16384];
    if (!read_state("getattrlist-reply", hex, sizeof hex)) {
        return fgetattrlist(fd, list, buf, size, options);
    }
    unsigned char *out = buf;
    size_t n = 0;
    for (const char *p = hex; p[0] != '\0' && p[1] != '\0' && n < size;) {
        int hi = hex_digit(p[0]), lo = hex_digit(p[1]);
        if (hi < 0 || lo < 0) {
            p++;
            continue;
        }
        out[n++] = (unsigned char)(hi * 16 + lo);
        p += 2;
    }
    memset(out + n, 0, size - n);
    return 0;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(const char *, struct stat *);
    int (*replacee)(const char *, struct stat *);
} interpose_lstat = {lstat_as_set, lstat};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(int, int);
    int (*replacee)(int, int);
} interpose_flock = {flock_as_set, flock};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    struct dirent *(*replacement)(DIR *);
    struct dirent *(*replacee)(DIR *);
} interpose_readdir = {readdir_as_set, readdir};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(int, void *, void *, size_t, unsigned int);
    int (*replacee)(int, void *, void *, size_t, unsigned int);
} interpose_fgetattrlist = {fgetattrlist_as_set, fgetattrlist};
