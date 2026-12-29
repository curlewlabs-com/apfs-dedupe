/*
 * The read-only look at a file: lstat, then, for a regular file that is not
 * dataless, its extent map. Every failure is part of the result; nothing here
 * prints or stops the run.
 *
 * The extent map is how a duplicate cloned on an earlier run is recognised.
 * F_LOG2PHYS_EXT maps a file offset to the device offset and length of the
 * contiguous run behind it, so walking it from byte 0 to the end gives the
 * file's whole map. Two files on one device with the same map share all their
 * storage: a block belongs to one allocation, so equal device offsets are
 * proof, never coincidence. A device offset only means something on its own
 * device, so the map carries the device of the descriptor it was read from.
 * Holes come back with a negative offset and are all recorded as -1, so equal
 * holes compare equal.
 *
 * A file whose map cannot be read whole has none, and is cloned as if it were
 * not shared: an empty file, any open or fcntl failure (a compressed file
 * whose bytes live in an attribute gives ENOTSUP, a protected one EPERM), a
 * run of zero, or a walk that does not end exactly at the size fstat gave.
 * The map is read with fcntl alone and never read(), so it cannot pull a
 * cloud file's bytes down. The open refuses only a symlink as the last
 * component: the dry-run must work on every release, and a symlinked
 * directory here can only make a map unreadable, which fails safe.
 *
 * A dataless file is never opened, since the apply skips it whatever its map
 * is. An fstat failure on the descriptor just opened, which lib/apply.py let
 * end the run, also leaves the file without a map.
 */
#include "inspect.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "memory.h"

static void read_extents(int fd, struct inspection *out) {
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) {
        return;
    }
    size_t count = 0;
    size_t room = 0;
    struct extent *extents = NULL;
    off_t offset = 0;
    while (offset < st.st_size) {
        struct log2phys l2p = {
            .l2p_flags = 0, .l2p_contigbytes = st.st_size - offset, .l2p_devoffset = offset};
        if (fcntl(fd, F_LOG2PHYS_EXT, &l2p) == -1 || l2p.l2p_contigbytes <= 0 ||
            l2p.l2p_contigbytes > st.st_size - offset) {
            free(extents);
            return;
        }
        if (count == room) {
            room = room == 0 ? 4 : room * 2;
            extents = grow_array(extents, room, sizeof *extents);
        }
        extents[count++] =
            (struct extent){.devoffset = l2p.l2p_devoffset < 0 ? -1 : l2p.l2p_devoffset,
                            .len = l2p.l2p_contigbytes};
        offset += l2p.l2p_contigbytes;
    }
    out->mapped = true;
    out->dev = st.st_dev;
    out->extent_count = count;
    out->extents = extents;
}

static void inspect(const struct path *file, struct inspection *out) {
    *out = (struct inspection){.error = 0};
    if (lstat(file->bytes, &out->st) != 0) {
        out->error = errno;
        return;
    }
    if (!S_ISREG(out->st.st_mode) || (out->st.st_flags & SF_DATALESS) != 0) {
        return;
    }
    int fd = open(file->bytes, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    read_extents(fd, out);
    close(fd);
}

void inspector_start(struct inspector *in, const struct path *files) {
    in->files = files;
    in->next = 0;
}

void inspector_take(struct inspector *in, struct inspection *out) {
    inspect(&in->files[in->next], out);
    in->next++;
}

bool same_extents(const struct inspection *a, const struct inspection *b) {
    return a->mapped && b->mapped && a->dev == b->dev && a->extent_count == b->extent_count &&
           memcmp(a->extents, b->extents, a->extent_count * sizeof *a->extents) == 0;
}

void inspection_free(struct inspection *in) {
    free(in->extents);
    in->extents = NULL;
}
