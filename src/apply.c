/*
 * apply: reads fclones' JSON report on stdin and replaces each duplicate it
 * holds with an APFS clone of its group's first file, or without --apply
 * prints the plan of clones it would make; the summary goes on stdout, and
 * the run's progress, warnings and per-file skips on stderr.
 *
 * Options, each a whole word with its value as the next argument:
 *
 *   --verbose          a line on stderr for each file left as it is
 *   --shared FILE      the prefilter's withheld clone sets, merged into the
 *                      report's groups (see report.c)
 *   --scan-seconds N, --files-scanned N
 *                      how long the wrapper's fclones scan took and how many
 *                      files it considered, for the summary's first line
 *   --apply            replace files; without it nothing is changed
 *   --work-dir DIR     the private directory an apply works in, required
 *                      with --apply (see work_dir.c)
 *   --report-busy      exit 75 rather than 0 when another run holds the work
 *                      directory; the wrapper's, so it knows nothing was done
 *
 * An apply starts, in this order: refusing a macOS before 15, the oldest
 * release the tool is built and tested on; making and checking the work
 * directory; taking its lock, which keeps a second apply out of the same
 * scope for as long as this process lives, without waiting; proving the
 * writer scan works (writer_scan.c); and noting what an earlier run left in
 * the work directory, which is never removed automatically. Each failure is
 * one line and status 1. Then the report is read.
 *
 * Files are inspected in report order, a whole group before any of its
 * duplicates is planned, on the pool's threads ahead of the main thread
 * (pool.c), which takes each inspection in that order and does everything
 * else (docs/architecture.md, "Inspecting files"); an apply checks whether
 * its batch of swaps is due before it takes each inspection (swaps.c). At
 * the end an apply settles what is pending, and after its summary says what
 * it could not check. It exits 71, EX_OSERR, when a scan for open files
 * could not be relied on and it stopped replacing files: nothing is wrong
 * with what it did, but it is not the run a status of 0 promises, and a
 * caller that sees only the status has no warning to read. A write to
 * standard output that failed is reported last, with status 1, or 71 if the
 * run stopped. So, in an apply, is one to standard error, where the warnings
 * naming the files a swap kept went: on standard output, if it still works,
 * with the work directory to look in.
 *
 * An apply ignores SIGPIPE, the one signal any subcommand of the engine
 * sets aside: a reader that closes stdout or stderr (an apply piped into
 * head) would otherwise end the run with swaps unsettled. With the signal
 * ignored the write fails, and the run settles every swap before it reports
 * that.
 */
#include <errno.h>
#include <inttypes.h>
#include <signal.h>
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
#include "pool.h"
#include "progress.h"
#include "quote.h"
#include "report.h"
#include "skips.h"
#include "swaps.h"
#include "work_dir.h"
#include "writer_scan.h"

static const char USAGE[] = "usage: apfs-dedupe-engine apply [--apply --work-dir DIR] [--verbose]\n"
                            "                                [--shared FILE] [--scan-seconds N]\n"
                            "                                [--files-scanned N] < REPORT\n";

struct options {
    bool apply, report_busy, verbose;
    const char *work_dir, *shared;
    bool has_scan_seconds, has_files_scanned;
    int64_t scan_seconds, files_scanned;
};

/*
 * A whole number up to 2^63 - 1, and down to -2^63 if SIGN: a scan's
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

/*
 * How many files the inspection may run ahead of the apply, the earlier
 * engine's figure: enough to keep the pool's threads busy. It bounds a count
 * of files, not an age: an inspection is as old, when the apply reaches its
 * file, as the swaps before it took, which the swap's checks allow for
 * (dedupe.c, swap.c).
 */
enum { INSPECT_AHEAD = 1024 };

static void inspect_item(const void *item, void *result, void *scratch) {
    (void)scratch;
    inspect(item, result);
}

/*
 * Puts R's files in the pool, in the order they are inspected, from the file
 * *FILE of group *GROUP on, for as long as it has room.
 */
static void put_ahead(struct pool *pool, const struct report *r, size_t *group, size_t *file) {
    while (!pool_full(pool)) {
        while (*group < r->group_count && *file == r->groups[*group].count) {
            (*group)++;
            *file = 0;
        }
        if (*group == r->group_count) {
            return;
        }
        pool_put(pool, &r->files[r->groups[*group].first + (*file)++]);
    }
}

static void print_summary(const struct options *o, const struct report *r, const struct totals *t,
                          const struct skips *skips) {
    /* Each stays within 2^64: a total cannot pass the report's files or their sizes. */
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
    fputs(o->apply ? "reclaimed: " : "would reclaim: ", stdout);
    print_space(stdout, t->reclaimed_logical, t->reclaimed_allocated);
    printf(" across %" PRIu64 " files\n", t->cloned);
    print_skips(stdout, skips);
}

static int cannot_use_work_dir(const char *work, const struct failure *f) {
    fputs("error: cannot use work directory ", stderr);
    print_path(stderr, work, strlen(work));
    fputs(": ", stderr);
    print_failure(stderr, f, NULL);
    fputc('\n', stderr);
    return 1;
}

/*
 * The checks an apply makes before it reads the report. Returns true with
 * *WORK_FD open on the work directory, and locked, when they all pass;
 * otherwise false, with *STATUS the exit status, each check that failed
 * having written its own line. The descriptor, and with it the lock, are
 * held until the process ends.
 */
static bool start_apply(const struct options *o, int *work_fd, int *status) {
    *status = 1;
    if (macos_major() < 15) {
        fputs("error: --apply requires macOS 15+, the oldest release apfs-dedupe is tested on.\n",
              stderr);
        return false;
    }
    if (o->work_dir == NULL) {
        fputs("error: --apply requires --work-dir.\n", stderr);
        return false;
    }
    const char *work = o->work_dir;
    struct failure f;
    if (!open_work_dir(work, work_fd, &f)) {
        cannot_use_work_dir(work, &f);
        return false;
    }
    if (flock(*work_fd, LOCK_EX | LOCK_NB) != 0) {
        if (errno != EWOULDBLOCK) {
            f = failure_of(errno);
            cannot_use_work_dir(work, &f);
            return false;
        }
        fputs("note: another apfs-dedupe run is applying in this scope (it holds ", stderr);
        print_path(stderr, work, strlen(work));
        fputs("); this run did nothing.\n", stderr);
        *status = o->report_busy ? EX_TEMPFAIL : 0;
        return false;
    }
    bool works;
    if (!writer_scan_works(*work_fd, &works, &f)) {
        cannot_use_work_dir(work, &f);
        return false;
    }
    if (!works) {
        fputs("error: the writer probe could not verify open file and writable mapping "
              "detection. Refusing to apply because a swap could lose a writer's data.\n",
              stderr);
        return false;
    }
    size_t leftovers;
    if (!count_entries(*work_fd, &leftovers, &f)) {
        cannot_use_work_dir(work, &f);
        return false;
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
    return true;
}

int apply(int argc, char **argv) {
    struct options o;
    if (!parse_options(argc, argv, &o)) {
        fputs(USAGE, stderr);
        return 2;
    }
    /* The per-file lines are written in pieces; a line at a time keeps each whole. */
    setvbuf(stderr, NULL, _IOLBF, 0);
    int work_fd = -1, status;
    if (o.apply && !start_apply(&o, &work_fd, &status)) {
        return status;
    }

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
    struct swaps *swaps = NULL;
    if (o.apply) {
        signal(SIGPIPE, SIG_IGN);
        swaps = alloc_array(1, sizeof *swaps);
        swaps_start(swaps, work_fd, o.work_dir, o.verbose, &skips);
    }
    struct totals t = {0};
    struct progress p;
    progress_start(&p, file_count, &skips, swaps != NULL ? &swaps->run.cloned : NULL);
    struct inspection *inspected = alloc_array(largest, sizeof *inspected);
    struct pool *pool = pool_start(INSPECT_AHEAD, sizeof(struct inspection), 0, inspect_item);
    size_t put_group = 0, put_file = 0;
    for (size_t g = 0; g < r.group_count; g++) {
        const struct path *files = &r.files[r.groups[g].first];
        size_t count = r.groups[g].count;
        for (size_t i = 0; i < count; i++) {
            if (swaps != NULL) {
                settle_due(swaps);
            }
            put_ahead(pool, &r, &put_group, &put_file);
            inspected[i] = *(struct inspection *)pool_next(pool);
            pool_release(pool);
        }
        dedupe_group(files, count, inspected, swaps, &skips, &t);
        for (size_t i = 0; i < count; i++) {
            inspection_free(&inspected[i]);
        }
        progress_advance(&p, count);
    }
    pool_stop(pool);
    free(inspected);
    if (swaps != NULL) {
        flush(swaps);
        t.cloned += swaps->run.cloned;
        t.reclaimed_logical += swaps->run.reclaimed_logical;
        t.reclaimed_allocated += swaps->run.reclaimed_allocated;
    }

    print_summary(&o, &r, &t, &skips);
    bool stopped = false;
    if (swaps != NULL) {
        print_blind_report(stdout, swaps, skips.counts[SKIP_UNVERIFIED]);
        stopped = swaps_stopped(swaps);
    }
    /*
     * The write that failed may be an earlier one, whose errno is gone, so
     * the line names no cause.
     */
    if (fflush(stdout) != 0 || ferror(stdout)) {
        fprintf(stderr, "error: could not write the %s to standard output\n",
                o.apply ? "summary" : "plan");
        return stopped ? EX_OSERR : 1;
    }
    if (o.apply && ferror(stderr)) {
        fputs("error: could not write warnings to standard error; check ", stdout);
        print_path(stdout, o.work_dir, strlen(o.work_dir));
        fputs(" for files a swap kept\n", stdout);
        fflush(stdout);
        return stopped ? EX_OSERR : 1;
    }
    return stopped ? EX_OSERR : 0;
}
