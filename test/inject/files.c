/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, gives a test
 * the moments between the engine's file-system calls and the file states no
 * test can make on demand.
 *
 * Replaced: lstat.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   hook, hook-on   the hook, as inject.h describes it. NAME is the path.
 *   dataless        paths, one per line. A successful lstat of one of them
 *                   adds SF_DATALESS to st_flags, as for a file whose bytes
 *                   a cloud provider has evicted, which only a signed-in
 *                   cloud account can make for real.
 */
#include <stdbool.h>
#include <sys/stat.h>

#include "inject.h"

static unsigned long lstat_calls;
static bool hook_running;

static int lstat_as_set(const char *path, struct stat *st) {
    if (hook_running) {
        return lstat(path, st);
    }
    unsigned long n = ++lstat_calls;
    run_hook("before", "lstat", n, path, &hook_running);
    int result = lstat(path, st);
    if (result == 0 && state_has_line("dataless", path)) {
        st->st_flags |= SF_DATALESS;
    }
    run_hook("after", "lstat", n, path, &hook_running);
    return result;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(const char *, struct stat *);
    int (*replacee)(const char *, struct stat *);
} interpose_lstat = {lstat_as_set, lstat};
