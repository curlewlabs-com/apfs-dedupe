/*
 * Duplicates the apply leaves as they are, counted by why: the counts the run
 * summary breaks down, and the per-file line --verbose adds.
 */
#ifndef SKIPS_H
#define SKIPS_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "failure.h"
#include "path.h"

/* Why a duplicate was left as it is. The summary lists them in this order. */
enum skip_kind {
    SKIP_PERMISSION,
    SKIP_SYMLINK,
    SKIP_HARD_LINKED,
    SKIP_CHANGED,
    SKIP_IN_USE,
    SKIP_UNVERIFIED,
    SKIP_DATALESS,
    SKIP_COMPRESSED_CANONICAL,
    SKIP_PROTECTED,
    SKIP_UNREADABLE,
    SKIP_KEPT,
    SKIP_KINDS
};

struct skips {
    bool verbose;
    uint64_t counts[SKIP_KINDS];
};

/*
 * Counts FILE as skipped for KIND. Under --verbose it also starts the
 * file's line on stderr, "skip FILE: ", and returns true: the caller then
 * writes why, and the newline.
 */
bool skip(struct skips *s, enum skip_kind kind, const struct path *file);

/*
 * Counts FILE as skipped because the call F describes failed, under the kind
 * its errno gives. The verbose line's reason is CONTEXT, which may be empty,
 * followed by F's text.
 */
void skip_failure(struct skips *s, const struct path *file, const char *context,
                  const struct failure *f);

uint64_t skips_total(const struct skips *s);

/* Writes the summary's breakdown of the skips, if there were any. */
void print_skips(FILE *out, const struct skips *s);

#endif
