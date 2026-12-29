/*
 * groups [--shared FILE]: read fclones' JSON report on standard input, and
 * the prefilter's shared-groups file if given, and write the merged groups an
 * apply would work through to standard output, in the shared-groups form
 * (src/json.c). The scripts do not call it; it shows how the engine reads a
 * report, which is where a misread path would become a clone of the wrong
 * file.
 *
 * Each group's file_len is the one its report or shared group gave, or 0, and
 * withheld is the shared file's.
 */
#include <stdio.h>
#include <string.h>

#include "commands.h"
#include "json.h"
#include "memory.h"
#include "report.h"

int groups(int argc, char **argv) {
    const char *shared = NULL;
    if (argc == 2 && strcmp(argv[0], "--shared") == 0) {
        shared = argv[1];
    } else if (argc != 0) {
        fputs("usage: apfs-dedupe-engine groups [--shared FILE]\n", stderr);
        return 2;
    }
    struct report r;
    if (!read_report(&r, shared)) {
        return 1;
    }
    struct shared_set *sets = alloc_array(r.group_count, sizeof *sets);
    for (size_t i = 0; i < r.group_count; i++) {
        sets[i] = (struct shared_set){.file_len = r.groups[i].file_len,
                                      .files = r.files + r.groups[i].first,
                                      .count = r.groups[i].count};
    }
    if (!json_write_shared(stdout, r.withheld, sets, r.group_count) || fflush(stdout) != 0) {
        fputs("error: could not write the groups to standard output\n", stderr);
        return 1;
    }
    return 0;
}
