/*
 * apply: reads fclones' JSON report on stdin and, so far, prints the plan of
 * clones a run would make, with its summary on stdout and the run's progress
 * and per-file skips on stderr. Without --apply it changes nothing. With
 * --apply it makes the checks an apply starts with, then refuses: replacing
 * files is still lib/apply.py's, which the wrapper runs.
 *
 * Options, each a whole word with its value as the next argument:
 *
 *   --verbose          a line on stderr for each file left as it is
 *   --shared FILE      the prefilter's withheld clone sets, merged into the
 *                      report's groups (see report.c)
 *   --scan-seconds N, --files-scanned N
 *                      how long the wrapper's fclones scan took and how many
 *                      files it considered, for the summary's first line
 *   --apply            replace files; so far only the checks before the
 *                      first swap are made, then it refuses
 *   --work-dir DIR     the private directory an apply works in, required
 *                      with --apply (see work_dir.c)
 *   --report-busy      exit 75 rather than 0 when another run holds the work
 *                      directory; the wrapper's, so it knows nothing was done
 *
 * An apply starts, in this order: refusing a macOS before 15, where clonefile
 * ignores CLONE_NOFOLLOW_ANY and a symlink could redirect a clone; making and
 * checking the work directory; taking its lock, which keeps a second apply
 * out of the same scope for as long as this process lives, without waiting;
 * proving the writer scan works (writer_scan.c); and noting what an earlier
 * run left in the work directory, which is never removed automatically. Each
 * failure is one line and status 1.
 *
 * Files are inspected in report order, a whole group before any of its
 * duplicates is planned, on the one thread (docs/architecture.md,
 * "Inspecting files").
 */
#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sysexits.h>

#include "commands.h"
#include "dedupe.h"
#include "failure.h"
#include "human.h"
#include "inspect.h"
#include "machine.h"
#include "memory.h"
#include "progress.h"
#include "quote.h"
#include "report.h"
#include "skips.h"
#include "work_dir.h"
#include "writer_scan.h"

static const char USAGE[] =
    "usage: apfs-dedupe-engine apply [--verbose] [--shared FILE] [--scan-seconds N]\n"
    "                                [--files-scanned N] < REPORT\n";

struct options {
    bool apply, report_busy, verbose;
    const char *work_dir, *shared;
    bool has_scan_seconds, has_files_scanned;
    int64_t scan_seconds, files_scanned;
};

/*
 * A whole number up to 2^63 - 1, and down to -2^63 if SIGNED: a scan's
 * seconds can be negative, as the wrapper's $(( )) of two clock readings can
 * make them, while a count of files cannot.
 */
static bool parse_int(const char *s, bool sign, int64_t *value) {
    bool negative = sign && *s == '-';
    if (negative) {
        s++;
    }
    if (*s == '\0') {
        return false;
    }
    uint64_t magnitude = 0;
    for (; *s != '\0'; s++) {
        if (*s < '0' || *s > '9') {
            return false;
        }
        unsigned digit = (unsigned)(*s - '0');
        if (magnitude > (UINT64_C(1) << 63) / 10 ||
            magnitude * 10 + digit > (UINT64_C(1) << 63) - (negative ? 0 : 1)) {
            return false;
        }
        magnitude = magnitude * 10 + digit;
    }
    *value = negative ? (int64_t)(0 - magnitude) : (int64_t)magnitude;
    return true;
}

static bool parse_options(int argc, char **argv, struct options *o) {
    *o = (struct options){.apply = false};
    for (int i = 0; i < argc; i++) {
        const char *a = argv[i];
        const char *value = i + 1 < argc ? argv[i + 1] : NULL;
        if (strcmp(a, "--apply") == 0) {
            o->apply = true;
        } else if (strcmp(a, "--report-busy") == 0) {
            o->report_busy = true;
        } else if (strcmp(a, "--verbose") == 0) {
            o->verbose = true;
        } else if (value == NULL) {
            return false;
        } else if (strcmp(a, "--work-dir") == 0) {
            o->work_dir = value;
            i++;
        } else if (strcmp(a, "--shared") == 0) {
            o->shared = value;
            i++;
        } else if (strcmp(a, "--scan-seconds") == 0) {
            o->has_scan_seconds = parse_int(value, true, &o->scan_seconds);
            if (!o->has_scan_seconds) {
                return false;
            }
            i++;
        } else if (strcmp(a, "--files-scanned") == 0) {
            o->has_files_scanned = parse_int(value, false, &o->files_scanned);
            if (!o->has_files_scanned) {
                return false;
            }
            i++;
        } else {
            return false;
        }
    }
    return true;
}

static void print_summary(const struct options *o, const struct report *r, const struct totals *t,
                          const struct skips *skips) {
    if (o->has_scan_seconds) {
        if (o->has_files_scanned) {
            fputs("scanned: ", stdout);
            /* Each is at most 2^63 - 1, so the sum fits. */
            printf("%" PRIu64 " files in ", (uint64_t)o->files_scanned + r->withheld);
        } else {
            fputs("scan completed in ", stdout);
        }
        print_duration(stdout, o->scan_seconds);
        fputc('\n', stdout);
    }
    if (r->has_found_size) {
        fputs("duplicates found by fclones: ", stdout);
        print_size(stdout, r->found_size);
        if (r->has_found_count) {
            printf(" logical in %" PRIu64 " files\n", r->found_count);
        } else {
            fputs(" logical in ? files\n", stdout);
        }
    }
    if (r->withheld != 0) {
        printf("not re-hashed: %" PRIu64 " files already sharing storage with an identical file\n",
               r->withheld);
    }
    if (t->already_shared != 0) {
        fputs("already saved by earlier clones: ", stdout);
        print_space(stdout, t->already_shared_logical, t->already_shared_allocated);
        printf(" across %" PRIu64 " files\n", t->already_shared);
    }
    fputs("would reclaim: ", stdout);
    print_space(stdout, t->reclaimed_logical, t->reclaimed_allocated);
    printf(" across %" PRIu64 " files\n", t->cloned);
    print_skips(stdout, skips);
}

static int cannot_use_work_dir(const char *work, const struct failure *f) {
    fputs("error: cannot use work directory ", stderr);
    print_path(stderr, work, strlen(work));
    fputs(": ", stderr);
    print_failure(stderr, f);
    fputc('\n', stderr);
    return 1;
}

/*
 * The checks an apply makes before it reads the report. Returns the exit
 * status: each check that fails has its own line, and when all of them pass
 * the apply still refuses, since replacing files is not here yet. The work
 * directory's descriptor, and its lock, are held until the process ends.
 */
static int start_apply(const struct options *o) {
    if (macos_major() < 15) {
        fputs("error: --apply requires macOS 15+ for symlink-safe cloning (CLONE_NOFOLLOW_ANY, "
              "absent before macOS 15).\n",
              stderr);
        return 1;
    }
    if (o->work_dir == NULL) {
        fputs("error: --apply requires --work-dir.\n", stderr);
        return 1;
    }
    const char *work = o->work_dir;
    struct failure f;
    int work_fd;
    if (!open_work_dir(work, &work_fd, &f)) {
        return cannot_use_work_dir(work, &f);
    }
    if (flock(work_fd, LOCK_EX | LOCK_NB) != 0) {
        /* The errors lib/apply.py caught as BlockingIOError, which flock gives only the first of.
         */
        if (errno != EWOULDBLOCK && errno != EALREADY && errno != EINPROGRESS) {
            f = failure_of(errno);
            return cannot_use_work_dir(work, &f);
        }
        fputs("note: another apfs-dedupe run is applying in this scope (it holds ", stderr);
        print_path(stderr, work, strlen(work));
        fputs("); this run did nothing.\n", stderr);
        return o->report_busy ? EX_TEMPFAIL : 0;
    }
    bool works;
    if (!writer_scan_works(work_fd, &works, &f)) {
        return cannot_use_work_dir(work, &f);
    }
    if (!works) {
        fputs("error: the writer probe could not verify open file and writable mapping "
              "detection. Refusing to apply because a swap could lose a writer's data.\n",
              stderr);
        return 1;
    }
    size_t leftovers;
    if (!count_entries(work_fd, &leftovers, &f)) {
        return cannot_use_work_dir(work, &f);
    }
    if (leftovers != 0) {
        fprintf(stderr, "note: %zu file(s) in ", leftovers);
        print_path(stderr, work, strlen(work));
        fputs(" were left by an interrupted run or a warning, or belong to a run still in "
              "progress. They are not deleted automatically: once no apfs-dedupe run is using "
              "this directory, check them, then remove them. A process that was writing one "
              "may still hold it open and write more, so leave such a file until that process "
              "has released it (lsof on the file is one way to look for holders).\n",
              stderr);
    }
    fputs("error: the writer probe passed, but this engine cannot replace files yet; --apply is "
          "not available in it yet.\n",
          stderr);
    return 2;
}

int apply(int argc, char **argv) {
    struct options o;
    if (!parse_options(argc, argv, &o)) {
        fputs(USAGE, stderr);
        return 2;
    }
    if (o.apply) {
        return start_apply(&o);
    }
    /* The per-file lines are written in pieces; a line at a time keeps each whole. */
    setvbuf(stderr, NULL, _IOLBF, 0);

    struct report r;
    if (!read_report(&r, o.shared)) {
        return 1;
    }
    uint64_t file_count = 0;
    size_t largest = 0;
    for (size_t g = 0; g < r.group_count; g++) {
        file_count += r.groups[g].count;
        if (r.groups[g].count > largest) {
            largest = r.groups[g].count;
        }
    }
    if (file_count != 0) {
        fprintf(stderr, "checking %" PRIu64 " files in %zu groups...\n", file_count, r.group_count);
    }

    struct skips skips = {.verbose = o.verbose};
    struct totals t = {0};
    struct progress p;
    progress_start(&p, file_count, &skips);
    struct inspection *inspected = alloc_array(largest, sizeof *inspected);
    for (size_t g = 0; g < r.group_count; g++) {
        const struct path *files = &r.files[r.groups[g].first];
        size_t count = r.groups[g].count;
        for (size_t i = 0; i < count; i++) {
            inspect(&files[i], &inspected[i]);
        }
        dedupe_group(files, count, inspected, &skips, &t);
        for (size_t i = 0; i < count; i++) {
            inspection_free(&inspected[i]);
        }
        progress_advance(&p, count);
    }
    free(inspected);

    print_summary(&o, &r, &t, &skips);
    /*
     * The write that failed may be an earlier one, whose errno is gone, so
     * the line names no cause.
     */
    if (fflush(stdout) != 0 || ferror(stdout)) {
        fputs("error: could not write the plan to standard output\n", stderr);
        return 1;
    }
    return 0;
}
