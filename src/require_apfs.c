/*
 * require-apfs SCOPE: exit 0 if SCOPE is on an APFS volume, or say why not on
 * stderr and exit 1.
 *
 * The callers have already checked that every scope is on the first scope's
 * volume, so this check of the first one covers them all. A dry-run makes it
 * too: a plan of clones that the volume cannot make would mislead.
 */
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>

#include "commands.h"
#include "quote.h"

/*
 * The kernel names the filesystem in ASCII. Anything else is shown as \xNN
 * rather than written raw into a terminal or a log.
 */
static void print_fstype(FILE *out, const struct statfs *fs) {
    size_t len = strnlen(fs->f_fstypename, sizeof fs->f_fstypename);
    if (len == 0) {
        fputs("unknown", out);
        return;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)fs->f_fstypename[i];
        if (c < 0x80) {
            putc(c, out);
        } else {
            fprintf(out, "\\x%02x", c);
        }
    }
}

int require_apfs(int argc, char **argv) {
    if (argc != 1) {
        fputs("usage: apfs-dedupe-engine require-apfs SCOPE\n", stderr);
        return 2;
    }
    const char *scope = argv[0];

    struct statfs fs;
    if (statfs(scope, &fs) != 0) {
        int error = errno;
        fputs("error: cannot determine filesystem for scope ", stderr);
        print_quoted(stderr, scope, strlen(scope));
        fprintf(stderr, ": [Errno %d] %s\n", error, strerror(error));
        return 1;
    }
    if (strncmp(fs.f_fstypename, "apfs", sizeof fs.f_fstypename) != 0) {
        fputs("error: scope ", stderr);
        print_quoted(stderr, scope, strlen(scope));
        fputs(" uses ", stderr);
        print_fstype(stderr, &fs);
        fputs(". An APFS volume is required.\n", stderr);
        return 1;
    }
    return 0;
}
