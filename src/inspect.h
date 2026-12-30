/*
 * The read-only look the apply takes at each file of the report before it
 * decides anything: its lstat and, for a regular file, its extent map.
 */
#ifndef INSPECT_H
#define INSPECT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/stat.h>

#include "path.h"

/* One contiguous run of a file: where it starts on the device, -1 for a hole. */
struct extent {
    int64_t devoffset;
    int64_t len;
};

/*
 * What one file looked like when it was inspected, which may no longer be
 * true when the apply reaches it; good only for deciding to leave a file
 * alone.
 *
 * error is lstat's errno, and 0 when st holds what it returned. mapped says
 * the file's whole extent map was read: extents[0, extent_count) on device
 * dev, in file order. It is false for anything but a regular file that is not
 * dataless, and for a file whose map cannot be read whole, such as an empty
 * or compressed one.
 */
struct inspection {
    int error;
    struct stat st;
    bool mapped;
    dev_t dev;
    size_t extent_count;
    struct extent *extents;
};

/* Fills OUT with the inspection of FILE. */
void inspect(const struct path *file, struct inspection *out);

/* Whether A and B were both mapped, on the same device, to the same runs. */
bool same_extents(const struct inspection *a, const struct inspection *b);

/* Frees what IN holds. */
void inspection_free(struct inspection *in);

#endif
