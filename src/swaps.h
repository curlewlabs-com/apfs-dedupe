/*
 * The apply's swaps as a run: the batch of swaps waiting for a writer scan,
 * the look before each swap, the scan that stops the run when it cannot be
 * relied on, and what the run could not check, for its summary.
 */
#ifndef SWAPS_H
#define SWAPS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>

#include "path.h"
#include "skips.h"
#include "swap.h"
#include "writer_scan.h"

/* The most swaps a batch holds before it is settled. */
enum { SETTLE_MAX_PENDING = 128 };

/*
 * look is the last look's scan, which decides what may be swapped; batch is
 * the scan a batch is settled against. unread holds the distinct pids a
 * reliable scan could not read, and stopped the blind spots of the scan that
 * stopped the run, sorted, empty until then.
 */
struct swaps {
    struct swap_run run;
    struct pending_swap pending[SETTLE_MAX_PENDING];
    size_t pending_count;
    struct writer_scan look, batch;
    uint64_t next_look_ns;
    pid_t *unread;
    size_t unread_count, unread_room;
    struct blind_spot *stopped;
    size_t stopped_count;
};

/* Starts a run's swaps in the work directory open on WORK_FD, at WORK_DIR. */
void swaps_start(struct swaps *s, int work_fd, const char *work_dir, bool verbose,
                 struct skips *skips);

/*
 * Settles the batch if it is full or its oldest swap has waited long enough.
 * The run asks before each duplicate and before it inspects each file.
 */
void settle_due(struct swaps *s);

/* Settles every pending swap against one writer scan made after them all. */
void flush(struct swaps *s);

/*
 * Whether DUP, which ST describes, must not be swapped: the run has stopped
 * swapping, or the last look saw a process holding it for writing. Counts
 * the skip when it must not.
 */
bool refuses(struct swaps *s, const struct path *dup, const struct stat *st);

/* Swaps a clone of CANONICAL in at DUP (see make_swap); takes DIRFD. */
void swap_in(struct swaps *s, const struct path *canonical, int dirfd, const struct path *dup,
             const struct stat *dst, uint64_t space_logical, uint64_t space_allocated);

/* Whether a scan that could not be relied on stopped the run's swapping. */
bool swaps_stopped(const struct swaps *s);

/*
 * Writes what the run could not check, for the summary: why it stopped
 * swapping, if it did, with UNVERIFIED the files it then left untried, and
 * the processes a run without root could not read.
 */
void print_blind_report(FILE *out, const struct swaps *s, uint64_t unverified);

#endif
