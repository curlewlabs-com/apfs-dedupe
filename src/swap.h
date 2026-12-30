/*
 * One swap: putting a clone of the canonical at a duplicate's path, with the
 * original moved into the work directory, and settling it once a writer scan
 * made after it says whether anything could still write either file.
 */
#ifndef SWAP_H
#define SWAP_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/stat.h>

#include "file_ops.h"
#include "path.h"
#include "skips.h"
#include "work_dir.h"
#include "writer_scan.h"

/* What the swaps of a run share, and what they add up to as each settles. */
struct swap_run {
    int work_fd;
    const char *work_dir;
    bool verbose;
    struct skips *skips;
    uint64_t cloned, reclaimed_logical, reclaimed_allocated;
};

/*
 * A swap waiting for its settlement. The clone is at dup, named dup_name in
 * dirfd, which it owns, and the original is tmp_name in the work directory.
 * displaced and clone are the two files' ids when the swap was made, and dev
 * the device of both. logical and allocated are the duplicate's sizes as the
 * swap found them, which the run counts as reclaimed once it settles;
 * space_logical and space_allocated are the inspection's, which the
 * "cloned" line prints. at is when it was made, on the monotonic clock.
 */
struct pending_swap {
    const struct path *canonical, *dup;
    const char *dup_name;
    char tmp_name[WORK_NAME_SIZE];
    int dirfd;
    uint32_t dev;
    struct file_id displaced, clone;
    uint64_t logical, allocated;
    uint64_t space_logical, space_allocated;
    uint64_t at_ns;
};

/*
 * Swaps a clone of CANONICAL in at DUP, which DST describes as the checks
 * before this found it, with DIRFD open on DUP's directory, and SPACE_* the
 * inspection's sizes. Takes DIRFD. Returns true with OUT filled when the
 * swap was made; otherwise the duplicate is as it was, its skip is counted,
 * and nothing of the swap is left but what a warning names.
 */
bool make_swap(struct swap_run *run, const struct path *canonical, int dirfd,
               const struct path *dup, const struct stat *dst, uint64_t space_logical,
               uint64_t space_allocated, struct pending_swap *out);

/*
 * Settles P against SCAN, which RELIABLE says can be relied on, and closes
 * its directory.
 */
void settle_swap(struct swap_run *run, struct pending_swap *p, const struct writer_scan *scan,
                 bool reliable);

/* Closes a directory descriptor the run owns; a failure ends the run. */
void close_dir(int fd);

#endif
