/*
 * One group of the report: which duplicates the apply leaves as they are, and
 * the plan for the rest.
 */
#ifndef DEDUPE_H
#define DEDUPE_H

#include <stddef.h>
#include <stdint.h>

#include "inspect.h"
#include "path.h"
#include "skips.h"
#include "swaps.h"

/*
 * What the run did, or in a dry-run would do. cloned and reclaimed_* are the
 * duplicates this run clones; already_shared* are duplicates that already
 * share all their storage with their canonical, from an earlier run, and are
 * left as they are. Sizes are logical (st_size, what fclones counted) and
 * allocated (st_blocks, what a clone frees).
 */
struct totals {
    uint64_t cloned, reclaimed_logical, reclaimed_allocated;
    uint64_t already_shared, already_shared_logical, already_shared_allocated;
};

/*
 * Clones the group FILES[0, COUNT), whose files INSPECTED describes in the
 * same order, through SWAPS, or with SWAPS NULL plans to: a "would clone"
 * line on stdout for each duplicate that would be cloned from FILES[0], a
 * skip for each one left as it is, and the plan added to T. An apply's
 * clones are counted on SWAPS as each batch settles.
 */
void dedupe_group(const struct path *files, size_t count, const struct inspection *inspected,
                  struct swaps *swaps, struct skips *skips, struct totals *t);

#endif
