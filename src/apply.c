/*
 * apply: reads fclones' JSON report on stdin and, so far, prints the plan of
 * clones a run would make, with its summary on stdout and the run's progress
 * and per-file skips on stderr. Without --apply it changes nothing, and with
 * --apply it refuses: replacing files is still lib/apply.py's, which the
 * wrapper runs.
 *
 * Options, each a whole word with its value as the next argument:
 *
 *   --verbose          a line on stderr for each file left as it is
 *   --shared FILE      the prefilter's withheld clone sets, merged into the
 *                      report's groups (see report.c)
 *   --scan-seconds N, --files-scanned N
 *                      how long the wrapper's fclones scan took and how many
 *                      files it considered, for the summary's first line
 *   --apply, --work-dir DIR, --report-busy
 *                      the apply's own; accepted, and --apply refused
 *
 * Files are inspected in report order, a whole group before any of its
 * duplicates is planned, on the main thread: one at a time is fast enough
 * that threads would add their complexity for little (docs/architecture.md,
 * "Inspecting on threads"). The worker count is still read and announced,
 * as the line a log reader knows, from the sysctls lib/apply.py read.
 */
#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "commands.h"
#include "dedupe.h"
#include "failure.h"
#include "human.h"
#include "inspect.h"
#include "machine.h"
#include "memory.h"
#include "progress.h"
#include "report.h"
#include "skips.h"

static const char USAGE[] =
    "usage: apfs-dedupe-engine apply [--verbose] [--shared FILE] [--scan-seconds N]\n"
    "                                [--files-scanned N] < REPORT\n";

struct options {
    bool apply, report_busy, verbose;
    const char *work_dir, *shared;
    bool has_scan_seconds, has_files_scanned;
    int64_t scan_seconds, files_scanned;
};

/* A whole number, optionally negative, as a shell's $(( )) writes one. */
static bool parse_int(const char *s, int64_t *value) {
    bool negative = *s == '-';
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
            o->has_scan_seconds = parse_int(value, &o->scan_seconds);
            if (!o->has_scan_seconds) {
                return false;
            }
            i++;
        } else if (strcmp(a, "--files-scanned") == 0) {
            o->has_files_scanned = parse_int(value, &o->files_scanned);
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

/* Writes A + B, which can pass 64 bits either way. */
static void print_sum(FILE *out, int64_t a, uint64_t b) {
    __extension__ __int128 sum = (__int128)a + b;
    if (sum < 0) {
        fputc('-', out);
        sum = -sum;
    }
    char digits[40];
    size_t n = 0;
    do {
        digits[n++] = (char)('0' + (int)(sum % 10));
        sum /= 10;
    } while (sum > 0);
    while (n > 0) {
        fputc(digits[--n], out);
    }
}

static void print_summary(const struct options *o, const struct report *r, const struct totals *t,
                          const struct skips *skips) {
    if (o->has_scan_seconds) {
        if (o->has_files_scanned) {
            fputs("scanned: ", stdout);
            print_sum(stdout, o->files_scanned, r->withheld);
            fputs(" files in ", stdout);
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

int apply(int argc, char **argv) {
    struct options o;
    if (!parse_options(argc, argv, &o)) {
        fputs(USAGE, stderr);
        return 2;
    }
    if (o.apply) {
        fputs("error: this engine's apply only plans so far; --apply is not available in it "
              "yet.\n",
              stderr);
        return 2;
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
    int workers = inspect_workers();
    if (file_count != 0) {
        fprintf(stderr, "checking %" PRIu64 " files in %zu groups on %d thread%s...\n", file_count,
                r.group_count, workers, workers != 1 ? "s" : "");
    }

    struct skips skips = {.verbose = o.verbose};
    struct totals t = {0};
    struct progress p;
    progress_start(&p, file_count, &skips);
    struct inspector in;
    inspector_start(&in, r.files);
    struct inspection *inspected = alloc_array(largest, sizeof *inspected);
    for (size_t g = 0; g < r.group_count; g++) {
        size_t count = r.groups[g].count;
        for (size_t i = 0; i < count; i++) {
            inspector_take(&in, &inspected[i]);
        }
        dedupe_group(&r.files[r.groups[g].first], count, inspected, &skips, &t);
        for (size_t i = 0; i < count; i++) {
            inspection_free(&inspected[i]);
        }
        progress_advance(&p, count);
    }
    free(inspected);

    print_summary(&o, &r, &t, &skips);
    if (fflush(stdout) != 0 || ferror(stdout)) {
        struct failure f = failure_of(errno);
        fputs("error: could not write the plan to standard output: ", stderr);
        print_failure(stderr, &f);
        fputc('\n', stderr);
        return 1;
    }
    return 0;
}
