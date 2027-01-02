/*
 * The progress line: "progress: D of T files checked (P%), S skipped, E
 * elapsed". The clock is read once at the start and once at each advance,
 * after a whole group, and the line is written when a minute has passed since
 * the start or the last line. It gives a percentage, not a time remaining: a
 * report starts with its biggest files, so the early rate says little about
 * the rest.
 */
#include "progress.h"

#include <inttypes.h>
#include <stdio.h>

#include "human.h"
#include "machine.h"

static const uint64_t PROGRESS_NS = 60 * UINT64_C(1000000000);

void progress_start(struct progress *p, uint64_t total, const struct skips *skips,
                    const uint64_t *cloned) {
    p->total = total;
    p->done = 0;
    p->skips = skips;
    p->cloned = cloned;
    p->started_ns = monotonic_ns();
    p->next_ns = p->started_ns + PROGRESS_NS;
}

void progress_advance(struct progress *p, uint64_t files) {
    p->done += files;
    uint64_t now = monotonic_ns();
    if (now < p->next_ns) {
        return;
    }
    p->next_ns = now + PROGRESS_NS;
    fprintf(stderr, "progress: %" PRIu64 " of %" PRIu64 " files checked (%" PRIu64 "%%), ", p->done,
            p->total, p->done * 100 / p->total);
    if (p->cloned != NULL) {
        fprintf(stderr, "%" PRIu64 " cloned, ", *p->cloned);
    }
    fprintf(stderr, "%" PRIu64 " skipped, ", skips_total(p->skips));
    print_duration(stderr, (int64_t)((now - p->started_ns) / UINT64_C(1000000000)));
    fputs(" elapsed\n", stderr);
}
