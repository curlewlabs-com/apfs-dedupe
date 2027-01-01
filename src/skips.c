/*
 * Duplicates left as they are, counted by why.
 *
 * On a broad run the skips are most of what could be said, and most of them,
 * privacy-protected folders above all, are nothing to act on one file at a
 * time. So they are counted, and the summary breaks them down by reason and
 * advises on the one reason a user can fix: granting Full Disk Access.
 * --verbose adds a line per file on stderr. A failed call is put under the
 * kind its errno gives: EPERM or EACCES is the permission case, ELOOP a
 * symlinked component that a no-follow call refused, and anything else is
 * "could not be examined".
 */
#include "skips.h"

#include <errno.h>
#include <inttypes.h>

#include "quote.h"

static const char *const LABELS[SKIP_KINDS] = {
    [SKIP_PERMISSION] = "unreadable (privacy protection or permissions)",
    [SKIP_SYMLINK] = "reached through a symlinked path component",
    [SKIP_HARD_LINKED] = "hard-linked elsewhere (a clone would break the link)",
    [SKIP_CHANGED] = "changed between the scan and the clone",
    [SKIP_IN_USE] = "open for writing by another process",
    [SKIP_UNVERIFIED] = "not tried: the run stopped replacing files (see the warning below)",
    [SKIP_DATALESS] = "cloud-evicted (a clone would re-download them)",
    [SKIP_COMPRESSED_CANONICAL] =
        ("their canonical is compressed (a clone of it would be made again on every run, "
         "and one given a plain file's flags would read as empty)"),
    [SKIP_PROTECTED] = ("protected: immutable, append-only or undeletable, or an ACL entry "
                        "denies deleting them or changing their attributes, they or their "
                        "canonical, or their owner, group, mode or ACL could not be given to a "
                        "clone (left as they are)"),
    [SKIP_UNREADABLE] = "could not be examined",
    [SKIP_KEPT] = ("could not be settled or cleaned up (kept in the work directory, see the "
                   "warnings above)"),
};

bool skip(struct skips *s, enum skip_kind kind, const struct path *file) {
    s->counts[kind]++;
    if (!s->verbose) {
        return false;
    }
    fputs("skip ", stderr);
    print_path(stderr, file->bytes, file->len);
    fputs(": ", stderr);
    return true;
}

static enum skip_kind failure_kind(int error) {
    if (error == EPERM || error == EACCES) {
        return SKIP_PERMISSION;
    }
    if (error == ELOOP) {
        return SKIP_SYMLINK;
    }
    return SKIP_UNREADABLE;
}

void skip_failure(struct skips *s, const struct path *file, const char *context,
                  const struct failure *f) {
    if (skip(s, failure_kind(f->error), file)) {
        fputs(context, stderr);
        print_failure(stderr, f, file);
        fputc('\n', stderr);
    }
}

uint64_t skips_total(const struct skips *s) {
    uint64_t total = 0;
    for (int kind = 0; kind < SKIP_KINDS; kind++) {
        total += s->counts[kind];
    }
    return total;
}

void print_skips(FILE *out, const struct skips *s) {
    uint64_t total = skips_total(s);
    if (total == 0) {
        return;
    }
    uint64_t largest = 0;
    for (int kind = 0; kind < SKIP_KINDS; kind++) {
        if (s->counts[kind] > largest) {
            largest = s->counts[kind];
        }
    }
    int width = snprintf(NULL, 0, "%" PRIu64, largest);
    fprintf(out, "skipped: %" PRIu64 " files\n", total);
    for (int kind = 0; kind < SKIP_KINDS; kind++) {
        if (s->counts[kind] != 0) {
            fprintf(out, "  %*" PRIu64 "  %s\n", width, s->counts[kind], LABELS[kind]);
        }
    }
    if (s->counts[SKIP_PERMISSION] != 0) {
        fputs("  to include privacy-protected folders (Desktop, Documents, Downloads, ...), "
              "run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled "
              "run cannot reach them\n",
              out);
    }
    if (!s->verbose) {
        fputs("  re-run with --verbose to list every skipped file\n", out);
    }
}
