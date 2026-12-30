/*
 * Which files some process could still write: every file a process holds
 * open for writing or, with the memory maps, has mapped writable. A swap must
 * never displace a file a writer could still change; the scan says which
 * files those are, and the probe proves that it sees both kinds of writer.
 */
#ifndef WRITER_SCAN_H
#define WRITER_SCAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/types.h>

#include "failure.h"

/* A file by device and inode, the device as the kernel's 32 bits. */
struct file_key {
    uint32_t dev;
    uint64_t ino;
};

/* Why a process could not be read. */
enum blind_kind {
    BLIND_LIST,      /* the process list itself failed; pid is 0 */
    BLIND_FDS,       /* its descriptors could not be listed */
    BLIND_MAP,       /* its memory map could not be read */
    BLIND_MAP_STUCK, /* its memory map did not advance */
};

/*
 * A process the scan could not read, kept as what a person needs to act on
 * it: its pid, its name as the kernel gives it (raw bytes, name_len of them),
 * and why, with the errno where there is one.
 */
struct blind_spot {
    pid_t pid;
    enum blind_kind kind;
    int error;
    size_t name_len;
    char name[256];
};

/*
 * What one scan found. files are sorted and distinct. The arrays are reused
 * by the next scan into the same struct; a struct of zeros is an empty one.
 */
struct writer_scan {
    struct file_key *files;
    size_t file_count, file_room;
    struct blind_spot *blind;
    size_t blind_count, blind_room;
};

/* Scans every process's descriptors and, if MAPS, memory maps, into S. */
void scan_writers(struct writer_scan *s, bool maps);

/*
 * Whether a file missing from S's files can be taken as written by no
 * process: not when the process list failed, nor, for root, when any process
 * could not be read. Without root, other users' processes are unreadable on
 * every scan and are accepted.
 */
bool scan_reliable(const struct writer_scan *s);

/* Whether S found KEY. */
bool scan_holds(const struct writer_scan *s, struct file_key key);

/* Writes why SPOT's process could not be read. */
void print_blind_reason(FILE *out, const struct blind_spot *spot);

/*
 * Orders two blind spots by pid, then name bytes, then reason, the order
 * lib/writer_scan.py's BlindSpot tuples sorted in; for qsort.
 */
int compare_blind_spots(const void *a, const void *b);

/*
 * Proves, with this process as the subject, that a scan sees a file held open
 * for writing and a file mapped writable after its descriptor is closed, using
 * two files it makes in the directory open on WORK_FD and removes. Sets *WORKS
 * to the answer; returns false, with F set, if the proof itself failed.
 */
bool writer_scan_works(int work_fd, bool *works, struct failure *f);

#endif
