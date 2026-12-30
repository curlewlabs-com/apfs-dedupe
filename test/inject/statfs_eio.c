/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, makes every
 * statfs call fail with EIO, a failure no volume in the test can be made to
 * give on demand.
 *
 * dyld reads the __interpose section of an inserted library and sends the
 * engine's calls to the second function to the first instead. The engine is
 * built as it always is; nothing in it knows about this file. It reads no
 * state; inject.h is here for what every library does as it starts.
 */
#include <errno.h>
#include <sys/mount.h>

#include "inject.h"

static int statfs_eio(const char *path, struct statfs *buf) {
    (void)path;
    (void)buf;
    errno = EIO;
    return -1;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(const char *, struct statfs *);
    int (*replacee)(const char *, struct statfs *);
} interpose_statfs = {statfs_eio, statfs};
