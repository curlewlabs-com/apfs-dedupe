/*
 * A file name as the engine carries it: the bytes a system call takes and
 * their length. The bytes are followed by a NUL, so they can be passed to a
 * system call as they are, and hold none themselves; the length is what every
 * bounds check goes by.
 */
#ifndef PATH_H
#define PATH_H

#include <stddef.h>

struct path {
    const char *bytes;
    size_t len;
};

#endif
