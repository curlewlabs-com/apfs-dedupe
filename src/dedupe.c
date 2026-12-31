/*
 * One group: the checks that leave a duplicate as it is, and the plan line
 * for the rest. Each skip is counted under its reason, and its --verbose line
 * says which check made it.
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
 *   - its canonical is compressed: a compressed file has no extent map, so a
 *     clone of one made on an earlier run is not recognised and would be
 *     made again on every run, its space reported again; and the metadata
 *     copy gives the clone the duplicate's flags, so a clone for a plain
 *     duplicate, its compressed flag cleared, would read as empty;
 *   - its extent map is the canonical's: it is a clone already, and is
 *     counted as space saved earlier;
 *   - it or its canonical is protected (see protect.c), since a clone takes
 *     the duplicate's flags and ACL and the canonical's flags, and could then
 *     be neither swapped in nor removed.
 *
 * The plan and its totals use the sizes from the inspection.
 *
 * An apply checks whether the batch is due before each duplicate, and for a
 * duplicate that passes these checks takes a fresh lstat, since the
 * inspection can be minutes old, and runs the candidate checks again on it.
 * One that is no longer the file inspected (device and inode) is left as it
 * is, as changed: its extent map was never compared, and it can be a clone
 * an earlier swap in this run made. So a file is swapped only if its
 * inspection found it not to be a clone already. The look (swaps.c) then
 * goes by its inode, and only the look catches a writer that mapped a file
 * and closed its descriptor. Then the duplicate's parent directory is
 * opened, refusing a symlink in any component, and the swap is anchored on
 * it, the work directory and the canonical (swap.c).
 */
#include "dedupe.h"

#include <errno.h>
#include <stdbool.h>
#include <stdio.h>

#include "file_ops.h"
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
    if ((canonical->st_flags & UF_COMPRESSED) != 0) {
        if (skip(skips, SKIP_COMPRESSED_CANONICAL, dup)) {
            fputs("its canonical is compressed; skipped without cloning\n", stderr);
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
                  struct swaps *swaps, struct skips *skips, struct totals *t) {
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
        if (swaps != NULL) {
            settle_due(swaps);
        }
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
        if (swaps == NULL) {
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
            continue;
        }
        struct stat fresh;
        if (lstat(dup->bytes, &fresh) != 0) {
            struct failure f = failure_named(errno, dup->bytes, dup->len);
            skip_failure(skips, dup, "", &f);
            continue;
        }
        if (!clone_candidate(dup, &fresh, &ci->st, skips)) {
            continue;
        }
        if (fresh.st_dev != seen->st.st_dev || fresh.st_ino != seen->st.st_ino) {
            if (skip(skips, SKIP_CHANGED, dup)) {
                fputs("replaced since it was inspected; left as it is\n", stderr);
            }
            continue;
        }
        if (refuses(swaps, dup, &fresh)) {
            continue;
        }
        int dirfd;
        struct failure f;
        if (!open_parent_dir(dup, &dirfd, &f)) {
            skip_failure(skips, dup, "cannot open parent dir: ", &f);
            continue;
        }
        swap_in(swaps, canonical, dirfd, dup, &fresh, logical, allocated);
    }
}
