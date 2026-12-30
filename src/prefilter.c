/*
 * prefilter: keep fclones from re-reading files that are already clones.
 *
 *   apfs-dedupe-engine prefilter --scope DIR... --min SIZE [--exclude GLOB]...
 *                                --shared-out FILE
 *
 * A re-run of apfs-dedupe over a tree it has already deduped finds the same
 * duplicate groups as the first run, and fclones would hash every byte of
 * every one of them again before the apply recognizes the clones and leaves
 * them alone. This runs first and takes those files out of fclones' input.
 *
 * It lists the scopes with getattrlistbulk(2) (bulk.c) and asks APFS for each
 * file's clone id and clone count. The clone id names the data stream a file
 * reads its extents from. clonefile(2) gives the clone the source's data
 * stream, and the first change to either file -- a write, a write through a
 * mapping once it reaches the file, a truncate, an extend, a punched hole --
 * moves the changed file to a new one. So two regular files of the same size
 * with the same clone id on the same device read the same extents: their
 * bytes are equal without reading them. getattrlist(2) documents the id as
 * the way to find "files that are pure clones of each other", and
 * test/test_prefilter.sh checks each of those changes on the volume it runs
 * on. ATTR_CMNEXT_PRIVATESIZE is not used: it counts bytes a snapshot still
 * holds as shared, so a file can report no private bytes and still differ
 * from every other file on the volume.
 *
 * For each set of such files only the first is given to fclones, which hashes
 * it as before (walk.c says which files can be in a set). The rest are
 * withheld and written to the --shared-out file, and the apply adds them back
 * to that file's group, or makes them a group of their own, where its own
 * extent-map check and, before any change, its byte compare still run on
 * every one of them.
 *
 * fclones still applies every filter itself: it reads the same --exclude,
 * --min, --one-fs, --hidden and --no-ignore options on its --stdin input.
 * This only decides which paths to offer it.
 *
 * Output: fclones' input on stdout, one path per line, and the withheld sets
 * in --shared-out. When nothing is withheld stdout is empty and the wrapper
 * runs the plain fclones walk. Status 3, with the reason on stderr, means the
 * prefilter cannot run with these arguments and the wrapper should do the
 * same; status 2 is a usage error and 1 a failure, after which the wrapper
 * also runs the plain walk.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "commands.h"
#include "exclude.h"
#include "json.h"
#include "memory.h"
#include "quote.h"
#include "scopes.h"
#include "walk.h"

static const char USAGE[] = "usage: apfs-dedupe-engine prefilter --scope DIR [--scope DIR]... "
                            "--min SIZE [--exclude GLOB]... --shared-out FILE\n";

enum { CANNOT_RUN = 3 };

/* Python's str.isspace over ASCII, as its \s read --min. */
static bool space(char c) {
    return c == ' ' || (c >= '\t' && c <= '\r') || (c >= 0x1c && c <= 0x1f);
}

/*
 * --min as a byte count no smaller than fclones' reading of it, or false if
 * it does not parse: digits and a unit, either side of each optional
 * whitespace. Each single-letter unit takes its binary value, the larger of
 * the two readings, so a size this admits is one fclones admits too. A count
 * past what 64 bits hold is that maximum, which no file reaches.
 */
static bool parse_min(const char *text, uint64_t *out) {
    static const struct {
        const char *name;
        uint64_t bytes;
    } units[] = {
        {"", 1},
        {"b", 1},
        {"k", 1ull << 10},
        {"kb", 1000},
        {"kib", 1ull << 10},
        {"m", 1ull << 20},
        {"mb", 1000000},
        {"mib", 1ull << 20},
        {"g", 1ull << 30},
        {"gb", 1000000000},
        {"gib", 1ull << 30},
        {"t", 1ull << 40},
        {"tb", 1000000000000},
        {"tib", 1ull << 40},
    };
    const char *p = text;
    while (space(*p)) {
        p++;
    }
    if (*p < '0' || *p > '9') {
        return false;
    }
    uint64_t count = 0;
    for (; *p >= '0' && *p <= '9'; p++) {
        uint64_t digit = (uint64_t)(*p - '0');
        count = count > (UINT64_MAX - digit) / 10 ? UINT64_MAX : count * 10 + digit;
    }
    while (space(*p)) {
        p++;
    }
    char unit[4];
    size_t unit_len = 0;
    for (; (*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z'); p++) {
        if (unit_len == sizeof unit - 1) {
            return false;
        }
        unit[unit_len++] = (char)(*p | 0x20);
    }
    unit[unit_len] = '\0';
    while (space(*p)) {
        p++;
    }
    if (*p != '\0') {
        return false;
    }
    for (size_t i = 0; i < sizeof units / sizeof units[0]; i++) {
        if (strcmp(unit, units[i].name) == 0) {
            *out = count > UINT64_MAX / units[i].bytes ? UINT64_MAX : count * units[i].bytes;
            return true;
        }
    }
    return false;
}

/* Says why the prefilter cannot run here, from what is already on stderr, and gives status 3. */
static int cannot_run(void) {
    fputs("; hashing every file\n", stderr);
    return CANNOT_RUN;
}

static void say_quoted(const char *before, const char *s, const char *after) {
    fprintf(stderr, "prefilter: %s", before);
    print_quoted(stderr, s, strlen(s));
    fputs(after, stderr);
}

/*
 * The first reason the prefilter cannot run with these arguments, said on
 * stderr; or 0, with the scopes to walk in *ACCEPTED.
 */
static int check(char *const *scopes, size_t scope_count, const char *min, uint64_t *min_size,
                 char *const *excludes, size_t exclude_count, struct scope_check *accepted) {
    if (!parse_min(min, min_size)) {
        say_quoted("cannot read --min ", min, "");
        return cannot_run();
    }
    for (size_t i = 0; i < exclude_count; i++) {
        if (exclude_unread(excludes[i])) {
            say_quoted("cannot read --exclude ", excludes[i], " the way fclones does");
            return cannot_run();
        }
    }
    struct scope_check c = check_scopes(scopes, scope_count);
    switch (c.problem) {
    case SCOPES_OK:
        *accepted = c;
        return 0;
    case SCOPE_NOT_DESCRIBABLE:
        say_quoted("cannot give fclones the scope ", c.scope, " on stdin");
        break;
    case SCOPE_UNLISTABLE:
        fputs("prefilter: cannot list ", stderr);
        print_path(stderr, c.scope, strlen(c.scope));
        fprintf(stderr, ": %s", strerror(c.error));
        break;
    case SCOPES_ON_TWO_VOLUMES:
        fputs("prefilter: scopes are on different volumes", stderr);
        break;
    case SCOPE_UNRESOLVABLE:
        fputs("prefilter: cannot resolve ", stderr);
        print_path(stderr, c.scope, strlen(c.scope));
        fprintf(stderr, ": %s", strerror(c.error));
        break;
    case SCOPES_OVERLAP:
        fputs("prefilter: scopes ", stderr);
        print_path(stderr, c.other, strlen(c.other));
        fputs(" and ", stderr);
        print_path(stderr, c.scope, strlen(c.scope));
        fputs(" overlap", stderr);
        break;
    }
    return cannot_run();
}

static bool write_shared(const char *path, const struct walk_result *r) {
    FILE *f = fopen(path, "w");
    if (f == NULL) {
        return false;
    }
    bool ok = json_write_shared(f, r->withheld, r->sets, r->set_count);
    if (fclose(f) != 0 || !ok) {
        if (errno == 0) {
            errno = EIO;
        }
        return false;
    }
    return true;
}

int prefilter(int argc, char **argv) {
    char **scopes = alloc_array((size_t)argc, sizeof *scopes);
    char **excludes = alloc_array((size_t)argc, sizeof *excludes);
    size_t scope_count = 0, exclude_count = 0;
    const char *min = NULL, *shared_out = NULL;
    for (int i = 0; i < argc; i += 2) {
        if (i + 1 >= argc) {
            fputs(USAGE, stderr);
            return 2;
        }
        if (strcmp(argv[i], "--scope") == 0) {
            scopes[scope_count++] = argv[i + 1];
        } else if (strcmp(argv[i], "--exclude") == 0) {
            excludes[exclude_count++] = argv[i + 1];
        } else if (strcmp(argv[i], "--min") == 0) {
            min = argv[i + 1];
        } else if (strcmp(argv[i], "--shared-out") == 0) {
            shared_out = argv[i + 1];
        } else {
            fputs(USAGE, stderr);
            return 2;
        }
    }
    if (scope_count == 0 || min == NULL) {
        fputs(USAGE, stderr);
        return 2;
    }
    uint64_t min_size;
    struct scope_check accepted;
    int status = check(scopes, scope_count, min, &min_size, excludes, exclude_count, &accepted);
    if (status != 0) {
        return status;
    }
    if (shared_out == NULL) {
        fputs(USAGE, stderr);
        return 2;
    }
    struct excludes x;
    excludes_init(&x, excludes, exclude_count);
    struct walk_result r;
    int error = walk_scopes(accepted.accepted, accepted.accepted_count, min_size, &x, &r);
    if (error != 0) {
        fputs("error: cannot examine ", stderr);
        print_path(stderr, r.failed_scope, strlen(r.failed_scope));
        fprintf(stderr, ": %s\n", strerror(error));
        return 1;
    }
    if (r.set_count > 0 &&
        (fwrite(r.offered, 1, r.offered_len, stdout) != r.offered_len || fflush(stdout) != 0)) {
        fprintf(stderr, "error: cannot write fclones' input: %s\n", strerror(errno));
        return 1;
    }
    errno = 0;
    if (!write_shared(shared_out, &r)) {
        int write_error = errno;
        fputs("error: cannot write the shared groups to ", stderr);
        print_path(stderr, shared_out, strlen(shared_out));
        fprintf(stderr, ": %s\n", strerror(write_error));
        return 1;
    }
    return 0;
}
