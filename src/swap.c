/*
 * One swap and its settlement, in the order docs/architecture.md explains
 * under "Concurrent writers".
 *
 * Making a swap. Every step is anchored on the descriptors of the parent
 * directory, the work directory and the canonical, each opened once with no
 * symlink followed, never on a path resolved again, so whoever owns a
 * directory on the way cannot swap a component to redirect the clone, the
 * metadata copy or the exchange:
 *
 *   1. The protection check again, on the duplicate as it is now, opened by
 *      name, and on the canonical, opened by its path with no symlink in it,
 *      which must also still be a regular file: the inspection that passed
 *      them can be minutes old, and a clone made for a protected file, or of
 *      a canonical that has become a directory, could not be removed.
 *      Either gets "skipped without cloning". The canonical must also still
 *      not be dataless, as its inspection found it, before it is opened and
 *      on the descriptor.
 *   2. The clone of the canonical into the work directory, from the
 *      descriptor its check was made on, so it is of the file that was
 *      checked whatever has been put at its name since. From here on the
 *      clone is the swap's to remove if the swap is not made, and only it.
 *   3. With the duplicate and the clone open: the duplicate must still be
 *      the file the checks judged (device and inode); its id is taken, then
 *      its bytes must still be the clone's, compared right before the swap,
 *      and it must still not be protected; then the clone takes its
 *      metadata, which sets its times, and its id is taken. The duplicate's
 *      id comes before the compare so that a write landing after the
 *      compare shows at settlement as a change.
 *   4. Both descriptors are closed, the clone's first, and the two names are
 *      exchanged in one atomic step.
 *
 * A failure at any step skips the duplicate under the kind its errno gives,
 * and a creation time refused by an ACL entry just copied onto the clone
 * skips it as protected, as does a clone that did not take the duplicate's
 * owner, group, permission bits and ACL, read back after the copy. The skip is
 * counted before the unused clone is removed; a clone that cannot be removed
 * gets a warning naming it, whatever the verbosity, and one already gone is
 * no failure.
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
 *     scan can be relied on, saw no writer on it, and it is unchanged. After
 *     the bytes differed the clone is kept whatever its id says: the compare
 *     cannot tell which side was written, and a write to the clone through a
 *     mapping reaches its modification time late too.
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
#include <string.h>
#include <unistd.h>

#include "human.h"
#include "machine.h"
#include "protect.h"
#include "quote.h"

static void print_work_file(FILE *out, const struct swap_run *run, const char *name) {
    print_path(out, run->work_dir, strlen(run->work_dir));
    fputc('/', out);
    print_path(out, name, strlen(name));
}

/* How the steps with both files open ended. */
enum open_outcome {
    READY,        /* the exchange can go ahead */
    SKIPPED,      /* a skip was counted */
    FAILED,       /* a call failed */
    TIMES_DENIED, /* the creation time was refused */
    OWNER_DENIED, /* the clone did not take the owner, group or mode */
    ACL_DENIED    /* the clone did not take the ACL */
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
    if (!file_id_of(src_fd, &out->displaced, f)) {
        return FAILED;
    }
    /* The plan's rule (dedupe.c), on the clone made, which has the canonical's flags. */
    struct stat clone;
    if (fstat(dst_fd, &clone) != 0) {
        *f = failure_of(errno);
        return FAILED;
    }
    if ((clone.st_flags & UF_COMPRESSED) != 0) {
        if (skip(run->skips, SKIP_COMPRESSED_CANONICAL, dup)) {
            fputs("its canonical is compressed; left as it is\n", stderr);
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
    /*
     * fcopyfile reports success when it could not set the owner, group or
     * mode, as for a duplicate of another owner in a run without root, and
     * the ACL's write is not checked as it is made (file_ops.c). Flags and
     * extended attributes are not read back: flags differ rightly between a
     * duplicate and a clone of its canonical, and fcopyfile replaces the
     * clone's extended attributes with the duplicate's.
     */
    struct stat from, to;
    if (fstat(src_fd, &from) != 0 || fstat(dst_fd, &to) != 0) {
        *f = failure_of(errno);
        return FAILED;
    }
    if (from.st_uid != to.st_uid || from.st_gid != to.st_gid ||
        (from.st_mode & ALLPERMS) != (to.st_mode & ALLPERMS)) {
        return OWNER_DENIED;
    }
    bool same_entries;
    if (!same_acl(src_fd, dst_fd, &same_entries, f)) {
        return FAILED;
    }
    if (!same_entries) {
        return ACL_DENIED;
    }
    if (!file_id_of(dst_fd, &out->clone, f)) {
        return FAILED;
    }
    return READY;
}

static void skip_dataless_canonical(struct swap_run *run, const struct path *canonical,
                                    const struct path *dup) {
    if (skip(run->skips, SKIP_DATALESS, dup)) {
        fputs("its canonical ", stderr);
        print_path(stderr, canonical->bytes, canonical->len);
        fputs(" is now dataless (cloud-evicted); skipped to avoid forcing a download\n", stderr);
    }
}

/*
 * The canonical's check and its clone into the work directory as TMP_NAME,
 * both on one descriptor: no lookup of its name comes between them. Returns
 * true once the clone exists; otherwise DUP's skip is counted.
 *
 * A canonical its cloud provider has evicted since its inspection would be
 * downloaded by the clone. An lstat, which reads no bytes, finds it before
 * it is opened, and the descriptor's flags find one evicted since the lstat.
 */
static bool clone_canonical(struct swap_run *run, const struct path *canonical,
                            const struct path *dup, const char *tmp_name) {
    struct failure f;
    struct stat before;
    if (lstat(canonical->bytes, &before) != 0) {
        f = failure_named(errno, canonical->bytes, canonical->len);
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    if ((before.st_flags & SF_DATALESS) != 0) {
        skip_dataless_canonical(run, canonical, dup);
        return false;
    }
    int fd;
    if (!open_canonical(canonical, &fd, &f)) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    struct stat st;
    bool ok = fstat(fd, &st) == 0;
    if (!ok) {
        f = failure_of(errno);
    } else if (!S_ISREG(st.st_mode)) {
        close(fd);
        if (skip(run->skips, SKIP_CHANGED, dup)) {
            fputs("its canonical ", stderr);
            print_path(stderr, canonical->bytes, canonical->len);
            fputs(" is no longer a regular file; skipped without cloning\n", stderr);
        }
        return false;
    } else if ((st.st_flags & SF_DATALESS) != 0) {
        close(fd);
        skip_dataless_canonical(run, canonical, dup);
        return false;
    } else if (locked_flags(st.st_flags)) {
        close(fd);
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            fputs("its canonical ", stderr);
            print_path(stderr, canonical->bytes, canonical->len);
            fputs(" is now immutable or undeletable; skipped without cloning\n", stderr);
        }
        return false;
    } else {
        ok = clone_into(fd, run->work_fd, tmp_name, &f);
    }
    close(fd);
    if (!ok) {
        skip_failure(run->skips, dup, "", &f);
    }
    return ok;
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
    close(look_fd);
    if (!ok) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    if (locked != NULL) {
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            fprintf(stderr, "%s; skipped without cloning\n", locked);
        }
        return false;
    }
    if (!clone_canonical(run, canonical, dup, out->tmp_name)) {
        return false;
    }
    *made = true;

    int src_fd, dst_fd;
    if (!open_in(dirfd, out->dup_name, O_RDONLY, &src_fd, &f)) {
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    /*
     * Read-only: nothing writes the clone's bytes, and the clone has its
     * canonical's mode, so an ordinary user's write open of the clone of a
     * read-only canonical is refused.
     */
    if (!open_in(run->work_fd, out->tmp_name, O_RDONLY, &dst_fd, &f)) {
        close(src_fd);
        skip_failure(run->skips, dup, "", &f);
        return false;
    }
    enum open_outcome outcome = check_and_copy(run, canonical, dup, dst, src_fd, dst_fd, out, &f);
    close(dst_fd);
    close(src_fd);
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
            print_failure(stderr, &f, dup);
            fputs("; left as it is\n", stderr);
        }
        return false;
    case OWNER_DENIED:
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            fputs("its owner, group or mode could not be given to its clone (an apply run as root "
                  "can); left as it is\n",
                  stderr);
        }
        return false;
    case ACL_DENIED:
        if (skip(run->skips, SKIP_PROTECTED, dup)) {
            fputs("its ACL could not be given to its clone; left as it is\n", stderr);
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
            struct failure f = failure_of(errno);
            fputs("warning: ", stderr);
            print_path(stderr, dup->bytes, dup->len);
            fputs(": could not remove the unused clone ", stderr);
            print_work_file(stderr, run, out->tmp_name);
            fputs(": ", stderr);
            print_failure(stderr, &f, NULL);
            fputc('\n', stderr);
        }
        close(dirfd);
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

static void print_why(FILE *out, const struct why *why, const struct path *dup) {
    fputs(why->what, out);
    if (why->name != NULL) {
        print_doubt(out, why->held, why->reliable, why->name);
    }
    if (why->f != NULL) {
        print_failure(out, why->f, dup);
    }
}

/* Leaves P's work file where it is, pointing the operator to it. */
static void keep(struct swap_run *run, const struct pending_swap *p, const struct why *why) {
    fputs("warning: ", stderr);
    print_path(stderr, p->dup->bytes, p->dup->len);
    fputs(": ", stderr);
    print_why(stderr, why, p->dup);
    fputs(". Check ", stderr);
    print_work_file(stderr, run, p->tmp_name);
    fputs("; it may hold data that is not at that path.\n", stderr);
    if (skip(run->skips, SKIP_KEPT, p->dup)) {
        print_why(stderr, why, p->dup);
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
        if (!open_in(p->dirfd, p->dup_name, O_RDONLY, &dup_fd, f)) {
            close(tmp_fd);
            return false;
        }
        bool ok = same_content(tmp_fd, dup_fd, &original_clean, f);
        close(dup_fd);
        close(tmp_fd);
        if (!ok) {
            return false;
        }
    }
    bool differed = compared && !original_clean;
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
    if (reliable && !clone_held && !differed &&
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
    struct why why = {"the original was put back, and ", "the clone", clone_held, reliable, NULL};
    if (differed && !clone_held) {
        why = (struct why){"the original was put back, and its bytes and the clone's differed",
                           NULL, false, false, NULL};
    }
    keep(run, p, &why);
    return true;
}

void settle_swap(struct swap_run *run, struct pending_swap *p, const struct writer_scan *scan,
                 bool reliable) {
    struct failure f;
    if (!settle_steps(run, p, scan, reliable, &f)) {
        keep(run, p, &(struct why){"could not settle it: ", NULL, false, false, &f});
    }
    close(p->dirfd);
}
