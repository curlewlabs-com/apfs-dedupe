/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, shows that
 * the pool's threads take work (src/pool.c): the main thread's lstat or
 * getattrlistbulk on a path in the state file hold-main (one per line; for
 * getattrlistbulk, the path its descriptor is open on) waits until another
 * thread has made one of the two calls. An engine whose threads take no item
 * waits for ever, and the bound (inject.h) ends it.
 */
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/attr.h>
#include <sys/param.h>
#include <sys/stat.h>

#include "inject.h"

static atomic_bool elsewhere;

static void hold(const char *path) {
    if (!pthread_main_np()) {
        atomic_store(&elsewhere, true);
    } else if (path != NULL && state_has_line("hold-main", path)) {
        while (!atomic_load(&elsewhere)) {
            usleep(1000);
        }
    }
}

static int lstat_held(const char *path, struct stat *st) {
    hold(path);
    return lstat(path, st);
}

static int getattrlistbulk_held(int dirfd, void *attrs, void *buf, size_t size, uint64_t options) {
    char path[MAXPATHLEN];
    int saved = errno;
    hold(fcntl(dirfd, F_GETPATH, path) == 0 ? path : NULL);
    errno = saved;
    return getattrlistbulk(dirfd, attrs, buf, size, options);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(const char *, struct stat *);
    int (*replacee)(const char *, struct stat *);
} interpose_lstat = {lstat_held, lstat};

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(int, void *, void *, size_t, uint64_t);
    int (*replacee)(int, void *, void *, size_t, uint64_t);
} interpose_getattrlistbulk = {getattrlistbulk_held, getattrlistbulk};
