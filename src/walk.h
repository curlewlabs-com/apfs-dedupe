/*
 * The prefilter's walk: the scopes' files split into fclones' input and the
 * sets of clones withheld from it. See walk.c.
 */
#ifndef WALK_H
#define WALK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "exclude.h"
#include "json.h"

struct walk_result {
    char *offered; /* the paths offered to fclones, each ending in a newline */
    size_t offered_len;
    struct shared_set *sets; /* in each, the file offered and then those withheld */
    size_t set_count;
    uint64_t withheld;
    const char *failed_scope; /* when the walk could not start, the scope it could not examine */
};

/*
 * Whether the LEN bytes at NAME can be carried by a line of fclones' --stdin,
 * which it reads as UTF-8 with a trailing carriage return stripped.
 */
bool describable(const char *name, size_t len);

/*
 * Walks the COUNT scopes check_scopes accepted, as they are and in that
 * order, offering files of at least MIN_SIZE bytes for withholding unless X
 * might exclude them. Returns
 * 0, or the errno with which the scope in out->failed_scope could not be
 * examined.
 */
int walk_scopes(char *const *scopes, size_t count, uint64_t min_size, const struct excludes *x,
                struct walk_result *out);

#endif
