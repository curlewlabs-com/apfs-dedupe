/*
 * One group: the checks that leave a duplicate as it is, in lib/apply.py's
 * order, and the plan line for the rest. Each skip is counted under its
 * reason, and its --verbose line says which check made it.
 *
 * The canonical is the group's first file, and the group ends at once if it
 * cannot be inspected, is not a regular file, or is dataless: a cloud file's
 * bytes would be pulled down to clone from it. A duplicate is left as it is,
 * checked in this order, when:
 *
 *   - it could not be inspected;
 *   - it is not a regular file (no skip is counted);
 *   - it is dataless;
 *   - it is the canonical's own inode under another name, which reclaims
 *     nothing (no skip is counted);
 *   - it has other links, which a clone would break while the other link
 *     kept its blocks;
 *   - its extent map is the canonical's: it is a clone already, and is
 *     counted as space saved earlier;
 *   - it or its canonical is protected (see protect.c), since a clone takes
 *     the duplicate's flags and ACL and the canonical's flags, and could then
 *     be neither swapped in nor removed.
 *
 * The plan and its totals use the sizes from the inspection.
 */
#include "dedupe.h"

#include <stdbool.h>
#include <stdio.h>

#include "human.h"
#include "protect.h"
#include "quote.h"

static uint64_t allocated_bytes(const struct stat *st) { return (uint64_t)st->st_blocks * 512; }

static bool clone_candidate(const struct path *dup, const struct stat *st,
                            const struct stat *canonical, struct skips *skips) {
    if (!S_ISREG(st->st_mode)) {
        return false;
    }
    if ((st->st_flags & SF_DATALESS) != 0) {
        if (skip(skips, SKIP_DATALESS, dup)) {
            fputs("dataless (cloud-evicted); skipped to avoid forcing a download\n", stderr);
        }
        return false;
    }
    if (st->st_dev == canonical->st_dev && st->st_ino == canonical->st_ino) {
        return false;
    }
    if (st->st_nlink > 1) {
        if (skip(skips, SKIP_HARD_LINKED, dup)) {
            fprintf(stderr,
                    "hard-linked (%u links); cloning would break the link and reclaim nothing\n",
                    (unsigned)st->st_nlink);
        }
        return false;
    }
    return true;
}

static bool protected(const struct path *dup, const struct stat *st, const struct path *canonical,
                      bool canonical_locked, struct skips *skips) {
    if (canonical_locked) {
        if (skip(skips, SKIP_PROTECTED, dup)) {
            fputs("its canonical ", stderr);
            print_path(stderr, canonical->bytes, canonical->len);
            fputs(" is immutable or undeletable; skipped without cloning\n", stderr);
        }
        return true;
    }
    if (locked_flags(st->st_flags)) {
        if (skip(skips, SKIP_PROTECTED, dup)) {
            fputs("immutable or undeletable; skipped without cloning\n", stderr);
        }
        return true;
    }
    bool denied;
    struct failure f;
    if (!path_denies_delete(dup, &denied, &f)) {
        skip_failure(skips, dup, "cannot read its ACL: ", &f);
        return true;
    }
    if (denied) {
        if (skip(skips, SKIP_PROTECTED, dup)) {
            fputs("an ACL entry denies deleting it; skipped without cloning\n", stderr);
        }
        return true;
    }
    return false;
}

void dedupe_group(const struct path *files, size_t count, const struct inspection *inspected,
                  struct skips *skips, struct totals *t) {
    const struct path *canonical = &files[0];
    const struct inspection *ci = &inspected[0];
    if (ci->error != 0) {
        struct failure f = failure_named(ci->error, canonical->bytes, canonical->len);
        skip_failure(skips, canonical, "cannot stat (skipping group): ", &f);
        return;
    }
    if (!S_ISREG(ci->st.st_mode)) {
        return;
    }
    if ((ci->st.st_flags & SF_DATALESS) != 0) {
        if (skip(skips, SKIP_DATALESS, canonical)) {
            fputs("dataless (cloud-evicted); skipping group to avoid forcing a download\n", stderr);
        }
        return;
    }
    bool canonical_locked = locked_flags(ci->st.st_flags);

    for (size_t i = 1; i < count; i++) {
        const struct path *dup = &files[i];
        const struct inspection *seen = &inspected[i];
        if (seen->error != 0) {
            struct failure f = failure_named(seen->error, dup->bytes, dup->len);
            skip_failure(skips, dup, "", &f);
            continue;
        }
        if (!clone_candidate(dup, &seen->st, &ci->st, skips)) {
            continue;
        }
        uint64_t logical = (uint64_t)seen->st.st_size;
        uint64_t allocated = allocated_bytes(&seen->st);
        if (same_extents(seen, ci)) {
            t->already_shared++;
            t->already_shared_logical += logical;
            t->already_shared_allocated += allocated;
            continue;
        }
        if (protected(dup, &seen->st, canonical, canonical_locked, skips)) {
            continue;
        }
        fputs("would clone ", stdout);
        print_path(stdout, canonical->bytes, canonical->len);
        fputs(" -> ", stdout);
        print_path(stdout, dup->bytes, dup->len);
        fputs("  (", stdout);
        print_space(stdout, logical, allocated);
        fputs(")\n", stdout);
        t->cloned++;
        t->reclaimed_logical += logical;
        t->reclaimed_allocated += allocated;
    }
}
