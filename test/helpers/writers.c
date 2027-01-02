/*
 * Test-only: writers [--maps] runs one writer scan through the engine's own
 * src/writer_scan.c and writes what it found: "reliable" or "unreliable",
 * then "file DEV INO" for each file, in the scan's order, then
 * "blind PID NAME: REASON" for each process it could not read, in the order
 * found. test/test_apply_start.sh runs it to reach the scan and its
 * reliability rule before the apply judges a scan; make test-build builds it
 * from the engine's sources with the sanitizers.
 */
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#include "quote.h"
#include "writer_scan.h"

int main(int argc, char **argv) {
    bool maps = argc == 2 && strcmp(argv[1], "--maps") == 0;
    if (argc > 2 || (argc == 2 && !maps)) {
        fputs("usage: writers [--maps]\n", stderr);
        return 2;
    }
    struct writer_scan s = {0};
    scan_writers(&s, maps);
    puts(scan_reliable(&s) ? "reliable" : "unreliable");
    for (size_t i = 0; i < s.file_count; i++) {
        printf("file %" PRIu32 " %" PRIu64 "\n", s.files[i].dev, s.files[i].ino);
    }
    for (size_t i = 0; i < s.blind_count; i++) {
        const struct blind_spot *b = &s.blind[i];
        printf("blind %d ", (int)b->pid);
        if (b->kind == BLIND_LIST) {
            fputs("the process list", stdout);
        } else {
            print_path(stdout, b->name, b->name_len);
        }
        fputs(": ", stdout);
        print_blind_reason(stdout, b);
        putchar('\n');
    }
    return 0;
}
