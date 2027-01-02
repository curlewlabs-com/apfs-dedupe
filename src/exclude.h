/*
 * The prefilter's two readings of --exclude globs, and the glob syntax it
 * does not read. fclones applies every --exclude itself; these readings only
 * decide what the prefilter offers it, each one-sided so that a difference
 * from fclones' rules costs time and never a file. See exclude.c.
 */
#ifndef EXCLUDE_H
#define EXCLUDE_H

#include <stdbool.h>
#include <stddef.h>

#include "path.h"

struct excludes {
    struct path *segments; /* every prune rule's segments, rule after rule */
    size_t *rule_ends;     /* rule i's segments end at rule_ends[i] */
    size_t rule_count;
    struct path *chunks; /* every pattern's literal chunks, pattern after pattern */
    size_t *pattern_ends;
    size_t pattern_count;
};

/* Reads the COUNT globs at GLOBS, which must outlive X. */
void excludes_init(struct excludes *x, char *const *globs, size_t count);

/*
 * Whether GLOB uses syntax fclones accepts and might_exclude does not read as
 * it does: an extended group, @(a|b) and its ?, *, + and ! forms, or a brace
 * group holding a brace, a set or an escape.
 */
bool exclude_unread(const char *glob);

/* Whether fclones would skip the whole directory at PATH: see exclude.c. */
bool prune_matches(const struct excludes *x, const char *path, size_t len);

/* Whether any --exclude might drop the file at PATH: see exclude.c. */
bool might_exclude(const struct excludes *x, const char *path, size_t len);

#endif
