/*
 * The apply's swaps as a run, in lib/apply.py's order (_Swaps), whose rules
 * docs/architecture.md explains under "Concurrent writers":
 *
 *   1. A swap puts a clone at the duplicate's path and moves the original
 *      into the work directory, where it waits for its batch's scan.
 *   2. A scan can be relied on unless it could not list processes or, as
 *      root, could not read one (writer_scan.c).
 *   3. The first scan that cannot be relied on ends swapping for the run,
 *      which exits 71.
 *   4. A batch is settled against one scan of descriptors made after its
 *      swaps. The look before a swap, which also walks memory maps and is
 *      made again every five minutes, is made with nothing pending and only
 *      decides what may be swapped.
 *   5. A batch is scanned once it holds SETTLE_MAX_PENDING swaps or its
 *      oldest has waited a quarter of a second.
 *
 * The bounds: a scan costs tens of milliseconds and a first run can swap
 * millions of files, so one scan per file could add a day; each pending swap
 * holds a directory descriptor, and the batch stays well under launchd's
 * default limit of 256 open files. The look takes seconds, so it cannot run
 * per batch, and a file mapped writable since the last one, with its
 * descriptor closed, goes unseen until the next. The blind report lists at
 * most BLIND_REPORT_MAX processes, enough to see a pattern, where a failure
 * hitting every process would otherwise print the whole process table into
 * a nightly log.
 */
#include "swaps.h"

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "machine.h"
#include "memory.h"
#include "quote.h"

static const uint64_t SETTLE_MAX_NS = 250 * UINT64_C(1000000);
static const uint64_t WRITER_MAP_REFRESH_NS = 300 * UINT64_C(1000000000);
enum { BLIND_REPORT_MAX = 20 };

void swaps_start(struct swaps *s, int work_fd, const char *work_dir, bool verbose,
                 struct skips *skips) {
    memset(s, 0, sizeof *s);
    s->run = (struct swap_run){
        .work_fd = work_fd, .work_dir = work_dir, .verbose = verbose, .skips = skips};
}

bool swaps_stopped(const struct swaps *s) { return s->stopped_count != 0; }

static int compare_pids(const void *a, const void *b) {
    pid_t x = *(const pid_t *)a, y = *(const pid_t *)b;
    return (x > y) - (x < y);
}

/* Adds the pids SCAN could not read to the run's unread, each once. */
static void add_unread(struct swaps *s, const struct writer_scan *scan) {
    for (size_t i = 0; i < scan->blind_count; i++) {
        if (s->unread_count == s->unread_room) {
            s->unread_room = s->unread_room == 0 ? 64 : s->unread_room * 2;
            s->unread = grow_array(s->unread, s->unread_room, sizeof *s->unread);
        }
        s->unread[s->unread_count++] = scan->blind[i].pid;
    }
    if (s->unread_count == 0) {
        return;
    }
    qsort(s->unread, s->unread_count, sizeof *s->unread, compare_pids);
    size_t kept = 1;
    for (size_t i = 1; i < s->unread_count; i++) {
        if (s->unread[i] != s->unread[kept - 1]) {
            s->unread[kept++] = s->unread[i];
        }
    }
    s->unread_count = kept;
}

/*
 * Scans for writers, with the memory maps if MAPS, settles every pending
 * swap against the result, and returns the scan. Only a batch's scan has
 * swaps to settle, since the look is made after the batch is settled.
 */
static const struct writer_scan *scan_and_settle(struct swaps *s, bool maps) {
    struct writer_scan *scan = maps ? &s->look : &s->batch;
    scan_writers(scan, maps);
    bool reliable = scan_reliable(scan);
    if (reliable) {
        add_unread(s, scan);
    } else {
        /*
         * Whatever made the scan unusable is likely to last, so a later swap
         * could only be put back, and each swap and undo is a window in which
         * a write to the file can be lost. The next run tries again.
         */
        free(s->stopped);
        s->stopped_count = scan->blind_count;
        s->stopped = alloc_array(scan->blind_count, sizeof *s->stopped);
        memcpy(s->stopped, scan->blind, scan->blind_count * sizeof *s->stopped);
        qsort(s->stopped, s->stopped_count, sizeof *s->stopped, compare_blind_spots);
        fputs("warning: a scan for open files could not be relied on, so this run replaces no "
              "more files. Each file it swapped and cannot verify is put back or kept, with a "
              "warning naming what to check, and the summary says what could not be checked.\n",
              stderr);
    }
    for (size_t i = 0; i < s->pending_count; i++) {
        settle_swap(&s->run, &s->pending[i], scan, reliable);
    }
    s->pending_count = 0;
    return scan;
}

void flush(struct swaps *s) {
    if (s->pending_count != 0) {
        scan_and_settle(s, false);
    }
}

void settle_due(struct swaps *s) {
    if (s->pending_count != 0 &&
        (s->pending_count >= SETTLE_MAX_PENDING ||
         (int64_t)(monotonic_ns() - s->pending[0].at_ns) >= (int64_t)SETTLE_MAX_NS)) {
        flush(s);
    }
}

bool refuses(struct swaps *s, const struct path *dup, const struct stat *st) {
    uint64_t now = monotonic_ns();
    if (now >= s->next_look_ns) {
        /*
         * The look takes seconds, and pending swaps would wait it out, so it
         * is made with nothing pending.
         */
        flush(s);
        if (!swaps_stopped(s)) {
            scan_and_settle(s, true);
        }
        s->next_look_ns = now + WRITER_MAP_REFRESH_NS;
    }
    if (swaps_stopped(s)) {
        if (skip(s->run.skips, SKIP_UNVERIFIED, dup)) {
            fputs("not swapped: the run stopped replacing files\n", stderr);
        }
        return true;
    }
    if (scan_holds(&s->look, (struct file_key){(uint32_t)st->st_dev, st->st_ino})) {
        if (skip(s->run.skips, SKIP_IN_USE, dup)) {
            fputs("open for writing by another process\n", stderr);
        }
        return true;
    }
    return false;
}

void swap_in(struct swaps *s, const struct path *canonical, int dirfd, const struct path *dup,
             const struct stat *dst, uint64_t space_logical, uint64_t space_allocated) {
    /* settle_due runs before each duplicate, so a batch never holds more than this. */
    if (s->pending_count == SETTLE_MAX_PENDING) {
        abort();
    }
    if (make_swap(&s->run, canonical, dirfd, dup, dst, space_logical, space_allocated,
                  &s->pending[s->pending_count])) {
        s->pending_count++;
    }
}

void print_blind_report(FILE *out, const struct swaps *s, uint64_t unverified) {
    if (swaps_stopped(s)) {
        fputs("warning: a scan for open files could not be relied on, so this run stopped "
              "replacing files:\n",
              out);
        size_t shown = s->stopped_count < BLIND_REPORT_MAX ? s->stopped_count : BLIND_REPORT_MAX;
        for (size_t i = 0; i < shown; i++) {
            const struct blind_spot *spot = &s->stopped[i];
            fputs("  ", out);
            if (spot->pid != 0) {
                fprintf(out, "pid %d (", (int)spot->pid);
                print_path(out, spot->name, spot->name_len);
                fputs("): ", out);
            }
            print_blind_reason(out, spot);
            fputc('\n', out);
        }
        if (s->stopped_count > BLIND_REPORT_MAX) {
            fprintf(out, "  ...and %zu more\n", s->stopped_count - BLIND_REPORT_MAX);
        }
        fprintf(out,
                "  Each swap it could not verify has a warning above naming a file in the work "
                "directory to check, and %llu more files were left as they were, so this run "
                "may have reclaimed less.\n",
                (unsigned long long)unverified);
        fputs("  This should not happen. A failure that keeps happening is worth investigating: "
              "please report it with the lines above.\n",
              out);
    }
    if (s->unread_count != 0) {
        fprintf(out,
                "note: not running as root, so %zu processes could not be read to check for "
                "open files.\n",
                s->unread_count);
        fputs("      A file one of them is writing could lose data. A run with sudo is expected "
              "to read every process, and stops and says so if it cannot.\n",
              out);
    }
}
