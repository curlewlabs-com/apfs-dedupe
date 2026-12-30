/*
 * The groups an apply works through: fclones' report with the prefilter's
 * withheld clones put back.
 */
#ifndef REPORT_H
#define REPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "path.h"

/*
 * Files [first, first + count) of the report's file list, which fclones found
 * to hold the same bytes; the first is the one the rest become clones of.
 * file_len is the size fclones or the prefilter gave, or 0 if it gave none;
 * the apply goes by what it finds on disk instead.
 */
struct group {
    size_t first;
    size_t count;
    uint64_t file_len;
};

struct report {
    struct path *files;
    struct group *groups;
    size_t group_count;
    /* header.stats in fclones' report: what it counted as redundant. */
    bool has_found_size, has_found_count;
    uint64_t found_size, found_count;
    /*
     * How many files the prefilter withheld from fclones, from the shared
     * file; at most 2^63 - 1, so that the summary can add it to the count of
     * files fclones considered, which the wrapper gives in that range.
     */
    uint64_t withheld;
};

/*
 * Reads fclones' JSON report from standard input and, if SHARED is not NULL,
 * the prefilter's shared-groups file at SHARED, and fills R with the merged
 * groups of two or more files. Paths point into buffers that live until the
 * process ends. On failure it says why on stderr, in one line, and returns
 * false.
 */
bool read_report(struct report *r, const char *shared);

#endif
