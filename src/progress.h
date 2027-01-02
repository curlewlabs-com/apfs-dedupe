/*
 * The progress line a run writes to stderr once a minute, so that a healthy
 * run that prints nothing per file looks different in a log from a hung one.
 */
#ifndef PROGRESS_H
#define PROGRESS_H

#include <stdint.h>

#include "skips.h"

/* cloned is the apply's count of files cloned so far, and NULL in a dry-run. */
struct progress {
    uint64_t total, done;
    const struct skips *skips;
    const uint64_t *cloned;
    uint64_t started_ns, next_ns;
};

/* Starts the clock on a run that will check TOTAL files. */
void progress_start(struct progress *p, uint64_t total, const struct skips *skips,
                    const uint64_t *cloned);

/* Counts FILES more as checked, and writes the line if a minute has passed since the last. */
void progress_advance(struct progress *p, uint64_t files);

#endif
