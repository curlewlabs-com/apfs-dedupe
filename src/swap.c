/*
 * One swap and its settlement, in lib/apply.py's order (_Swaps.swap_in and
 * _Swaps._settle), which docs/architecture.md explains under "Concurrent
 * writers".
 *
 * Making a swap. Every step after the parent directory's open is anchored on
 * that directory's descriptor and the work directory's, never a path
 * resolved again, so whoever owns a directory on the way cannot swap a
 * component to redirect the clone, the metadata copy or the exchange:
 *
 *   1. The protection check again, on the duplicate as it is now, opened by
 *      name, and on the canonical: the inspection that passed it can be
 *      seconds old, and a clone made for a protected file could not be
 *      removed. A protected file gets "skipped without cloning".
 *   2. The clone of the canonical into the work directory. From here on the
 *      clone is the swap's to remove if the swap is not made, and only it.
 *   3. With the duplicate and the clone open: the duplicate must still be
 *      the file the checks judged (device and inode), its bytes must still
 *      be the clone's, compared right before the swap, and it must still not
 *      be protected; then the clone takes its metadata, and both files' ids
 *      are taken.
 *   4. Both descriptors are closed, the clone's first, and the two names are
 *      exchanged in one atomic step.
 *
 * A failure at any step skips the duplicate under the kind its errno gives,
 * and a creation time refused by an ACL entry just copied onto the clone
 * skips it as protected. The skip is counted before the unused clone is
 * removed; a clone that cannot be removed gets a warning naming it, whatever
 * the verbosity, and one already gone is no failure.
 *
 * As in Python, each close is part of the step it ends: a failure to close a
 * descriptor replaces the failure the step had, if any, and is handled as
 * the step's. So a close that fails after a skip was counted counts the file
 * a second time, as lib/apply.py does.
 *
 * Settling a swap against a scan made after it:
 *
 *   - The original is clean if the scan can be relied on, saw no writer on
 *     it, and it is unchanged; the path is the clone if its id is still the
 *     clone's. When both hold, the bytes get the last word, since a write
 *     through a mapping reaches the modification time late.
 *   - A clean original is removed: the swap is done, and counted, or, if the
 *     path was written after the swap, left as written.
 *   - Otherwise, while the path still holds the clone, sampled again just
 *     before, the original is put back, and the clone is removed only if the
 *     scan can be relied on, saw no writer on it, and it is unchanged.
 *   - Whatever is neither removed nor put back stays in the work directory,
 *     with a warning that says why and names it.
 *
 * A failure in any settlement step keeps the swap the same way, with the
 * failure as the reason.
 */
#include "swap.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "human.h"
#include "machine.h"
#include "protect.h"
#include "quote.h"

void close_dir(int fd) {
    if (close(fd) != 0) {
        struct failure f = failure_of(errno);
        fputs("error: cannot close a directory the run opened: ", stderr);
        print_failure(stderr, &f);
        fputc('\n', stderr);
        exit(1);
    }
}

/* Closes FD as the end of a step that has failed already if *OK is false. */
static void close_in_step(int fd, bool *ok, struct failure *f) {
    if (close(fd) != 0) {
        *f = failure_of(errno);
        *ok = false;
    }
}

static void print_work_file(FILE *out, const struct swap_run *run, const char *name) {
    print_path(out, run->work_dir, strlen(run->work_dir));
    fputc('/', out);
    print_path(out, name, strlen(name));
}

/* How the steps with both files open ended. */
enum open_outcome {
    READY,       /* the exchange can go ahead */
    SKIPPED,     /* a skip was counted */
    FAILED,      /* a call failed */
    TIMES_DENIED /* the creation time was refused */
};

static enum open_outcome check_and_copy(struct swap_run *run, const struct path *canonical,
                                        const struct path *dup, const struct stat *dst, int src_fd,
                                        int dst_fd, struct pending_swap *out, struct failure *f) {
    struct stat now;
    if (fstat(src_fd, &now) != 0) {
        *f = failure_of(errno);
        return FAILED;
    }
    if (now.st_dev != dst->st_dev || now.st_ino != dst->st_ino) {
        if (skip(run->skips, SKIP_CHANGED, dup)) {
            fputs("replaced since it was checked; left as it is\n", stderr);
        }
        return SKIPPED;
    }
    bool same;
    if (!same_content(dst_fd, src_fd, &same, f)) {
        return FAILED;
    }
    if (!same) {
        if (skip(run->skips, SKIP_CHANGED, dup)) {
            fputs("changed since scan, no longer identical to ", stderr);
            print_path(stderr, canonical->bytes, canonical->len);
            fputc('\n', stderr);
        }
        return SKIPPED;
    }
    const char *locked;
    if (!fd_protection(src_fd, &locked, f)) {
        return FAILED;
    }
    if (locked != NULL) {
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            fprintf(stderr, "%s; left as it is\n", locked);
        }
        return SKIPPED;
    }
    bool times_denied;
    if (!copy_metadata(src_fd, dst_fd, &times_denied, f)) {
        return times_denied ? TIMES_DENIED : FAILED;
    }
    if (!file_id_of(src_fd, &out->displaced, f) || !file_id_of(dst_fd, &out->clone, f)) {
        return FAILED;
    }
    return READY;
}

/*
 * The steps from the protection check to the exchange. Returns true when the
 * names were exchanged; sets *MADE once the clone exists.
 */
static bool swap_steps(struct swap_run *run, const struct path *canonical, int dirfd,
                       const struct path *dup, const struct stat *dst, struct pending_swap *out,
                       bool *made) {
    struct failure f;
    int look_fd;
    if (!open_in(dirfd, out->dup_name, O_RDONLY, &look_fd, &f)) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    const char *locked = NULL;
    bool ok = fd_protection(look_fd, &locked, &f);
    close_in_step(look_fd, &ok, &f);
    bool canonical_locked = false;
    if (ok && locked == NULL) {
        struct stat cst;
        if (lstat(canonical->bytes, &cst) != 0) {
            f = failure_named(errno, canonical->bytes, canonical->len);
            ok = false;
        } else {
            canonical_locked = locked_flags(cst.st_flags);
        }
    }
    if (!ok) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    if (locked != NULL || canonical_locked) {
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            if (locked != NULL) {
                fputs(locked, stderr);
            } else {
                fputs("its canonical ", stderr);
                print_path(stderr, canonical->bytes, canonical->len);
                fputs(" is now immutable or undeletable", stderr);
            }
            fputs("; skipped without cloning\n", stderr);
        }
        return false;
    }
    if (!clone_into(canonical, run->work_fd, out->tmp_name, &f)) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    *made = true;

    enum open_outcome outcome;
    int src_fd, dst_fd;
    if (!open_in(dirfd, out->dup_name, O_RDONLY, &src_fd, &f)) {
        outcome = FAILED;
    } else {
        if (!open_in(run->work_fd, out->tmp_name, O_RDWR, &dst_fd, &f)) {
            outcome = FAILED;
        } else {
            outcome = check_and_copy(run, canonical, dup, dst, src_fd, dst_fd, out, &f);
            bool closed = true;
            close_in_step(dst_fd, &closed, &f);
            if (!closed) {
                outcome = FAILED;
            }
        }
        bool closed = true;
        close_in_step(src_fd, &closed, &f);
        if (!closed) {
            outcome = FAILED;
        }
    }
    if (outcome == READY && !exchange(run->work_fd, out->tmp_name, dirfd, out->dup_name, &f)) {
        outcome = FAILED;
    }
    switch (outcome) {
    case READY:
        return true;
    case SKIPPED:
        return false;
    case TIMES_DENIED:
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            print_failure(stderr, &f);
            fputs("; left as it is\n", stderr);
        }
        return false;
    case FAILED:
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    return false;
}

bool make_swap(struct swap_run *run, const struct path *canonical, int dirfd,
               const struct path *dup, const struct stat *dst, uint64_t space_logical,
               uint64_t space_allocated, struct pending_swap *out) {
    const char *slash = strrchr(dup->bytes, '/');
    out->dup_name = slash != NULL ? slash + 1 : dup->bytes;
    new_work_name(out->tmp_name);
    bool made = false;
    if (!swap_steps(run, canonical, dirfd, dup, dst, out, &made)) {
        if (made && unlinkat(run->work_fd, out->tmp_name, 0) != 0 && errno != ENOENT) {
            struct failure f = failure_named(errno, out->tmp_name, strlen(out->tmp_name));
            fputs("warning: ", stderr);
            print_path(stderr, dup->bytes, dup->len);
            fputs(": could not remove the unused clone ", stderr);
            print_work_file(stderr, run, out->tmp_name);
            fputs(": ", stderr);
            print_failure(stderr, &f);
            fputc('\n', stderr);
        }
        close_dir(dirfd);
        return false;
    }
    out->canonical = canonical;
    out->dup = dup;
    out->dirfd = dirfd;
    out->dev = (uint32_t)dst->st_dev;
    out->logical = (uint64_t)dst->st_size;
    out->allocated = (uint64_t)dst->st_blocks * 512;
    out->space_logical = space_logical;
    out->space_allocated = space_allocated;
    out->at_ns = monotonic_ns();
    return true;
}

/* Why a file that failed its settlement checks may hold a write. */
static void print_doubt(FILE *out, bool held, bool reliable, const char *name) {
    if (held) {
        fprintf(out, "a process had %s open for writing", name);
    } else if (!reliable) {
        fprintf(out, "processes could not be checked for writers to %s", name);
    } else {
        fprintf(out, "%s changed", name);
    }
}

/*
 * Why a swap is kept: WHAT, then a doubt about NAME (held, reliable) if NAME
 * is not NULL, or F's text if F is not NULL.
 */
struct why {
    const char *what;
    const char *name;
    bool held, reliable;
    const struct failure *f;
};

static void print_why(FILE *out, const struct why *why) {
    fputs(why->what, out);
    if (why->name != NULL) {
        print_doubt(out, why->held, why->reliable, why->name);
    }
    if (why->f != NULL) {
        print_failure(out, why->f);
    }
}

/* Leaves P's work file where it is, pointing the operator to it. */
static void keep(struct swap_run *run, const struct pending_swap *p, const struct why *why) {
    fputs("warning: ", stderr);
    print_path(stderr, p->dup->bytes, p->dup->len);
    fputs(": ", stderr);
    print_why(stderr, why);
    fputs(". Check ", stderr);
    print_work_file(stderr, run, p->tmp_name);
    fputs("; it may hold data that is not at that path.\n", stderr);
    if (skip(run->skips, SKIP_KEPT, p->dup)) {
        print_why(stderr, why);
        fputc('\n', stderr);
    }
}

/* Whether NAME in DIRFD is the file ID describes; false if it is absent. */
static bool is_file(int dirfd, const char *name, const struct file_id *id, bool *is,
                    struct failure *f) {
    bool present;
    struct file_id now;
    if (!file_id_at(dirfd, name, &present, &now, f)) {
        return false;
    }
    *is = present && same_file_id(&now, id);
    return true;
}

static bool settle_steps(struct swap_run *run, const struct pending_swap *p,
                         const struct writer_scan *scan, bool reliable, struct failure *f) {
    bool original_held = scan_holds(scan, (struct file_key){p->dev, p->displaced.ino});
    bool clone_held = scan_holds(scan, (struct file_key){p->dev, p->clone.ino});
    bool original_clean = false;
    if (reliable && !original_held &&
        !is_file(run->work_fd, p->tmp_name, &p->displaced, &original_clean, f)) {
        return false;
    }
    bool path_is_clone;
    if (!is_file(p->dirfd, p->dup_name, &p->clone, &path_is_clone, f)) {
        return false;
    }
    bool compared = original_clean && path_is_clone;
    if (compared) {
        int tmp_fd, dup_fd;
        if (!open_in(run->work_fd, p->tmp_name, O_RDONLY, &tmp_fd, f)) {
            return false;
        }
        bool ok = open_in(p->dirfd, p->dup_name, O_RDONLY, &dup_fd, f);
        if (ok) {
            ok = same_content(tmp_fd, dup_fd, &original_clean, f);
            close_in_step(dup_fd, &ok, f);
        }
        close_in_step(tmp_fd, &ok, f);
        if (!ok) {
            return false;
        }
    }
    if (original_clean) {
        if (unlinkat(run->work_fd, p->tmp_name, 0) != 0) {
            *f = failure_named(errno, p->tmp_name, strlen(p->tmp_name));
            return false;
        }
        if (path_is_clone) {
            if (run->verbose) {
                fputs("cloned ", stdout);
                print_path(stdout, p->canonical->bytes, p->canonical->len);
                fputs(" -> ", stdout);
                print_path(stdout, p->dup->bytes, p->dup->len);
                fputs("  (", stdout);
                print_space(stdout, p->space_logical, p->space_allocated);
                fputs(")\n", stdout);
            }
            run->cloned++;
            run->reclaimed_logical += p->logical;
            run->reclaimed_allocated += p->allocated;
        } else if (skip(run->skips, SKIP_CHANGED, p->dup)) {
            fputs("written after the swap; left as written\n", stderr);
        }
        return true;
    }
    if (!path_is_clone) {
        keep(run, p,
             &(struct why){"the path changed during the swap, and ", "the original", original_held,
                           reliable, NULL});
        return true;
    }
    /*
     * Sampled again before a rollback: a file saved over the path since the
     * first sample is what the compare read, and rolling back would move that
     * save off its path.
     */
    bool still_clone;
    if (!is_file(p->dirfd, p->dup_name, &p->clone, &still_clone, f)) {
        return false;
    }
    if (!still_clone) {
        struct why why = {"the path changed during settlement, and ", "the original", original_held,
                          reliable, NULL};
        if (compared) {
            why = (struct why){"the path changed during settlement, and the original was kept",
                               NULL, false, false, NULL};
        }
        keep(run, p, &why);
        return true;
    }
    if (!exchange(run->work_fd, p->tmp_name, p->dirfd, p->dup_name, f)) {
        return false;
    }
    /*
     * The id shows only writes already made. A descriptor opened on the clone
     * while it was at the path can write after this, and a removed clone
     * would take those writes with it.
     */
    bool clone_clean = false;
    if (reliable && !clone_held &&
        !is_file(run->work_fd, p->tmp_name, &p->clone, &clone_clean, f)) {
        return false;
    }
    if (clone_clean) {
        if (unlinkat(run->work_fd, p->tmp_name, 0) != 0) {
            *f = failure_named(errno, p->tmp_name, strlen(p->tmp_name));
            return false;
        }
        if (skip(run->skips, original_held ? SKIP_IN_USE : SKIP_CHANGED, p->dup)) {
            fputs("changed or held open during the swap; restored\n", stderr);
        }
        return true;
    }
    keep(run, p,
         &(struct why){"the original was put back, and ", "the clone", clone_held, reliable, NULL});
    return true;
}

void settle_swap(struct swap_run *run, struct pending_swap *p, const struct writer_scan *scan,
                 bool reliable) {
    struct failure f;
    if (!settle_steps(run, p, scan, reliable, &f)) {
        keep(run, p, &(struct why){"could not settle it: ", NULL, false, false, &f});
    }
    close_dir(p->dirfd);
}
