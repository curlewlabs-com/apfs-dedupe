/*
 * apfs-dedupe-engine: the compiled part of apfs-dedupe. apfs-dedupe.sh and
 * install-daily.sh run it, one subcommand for each step they hand to it.
 *
 * It trusts nothing about where it was started from: it reads no file beside
 * itself, and nothing it reads from its environment decides what it trusts,
 * so the same build behaves the same wherever it is installed and whoever
 * starts it. Besides its arguments, its own code reads only these (the system
 * libraries read their own variables, such as dyld's DYLD_ ones, as they do
 * for any program):
 *
 *   - HOME, or the real user ID's home directory in the account database when
 *     HOME is unset or empty, in with-cache-lock and clear-cache, to find
 *     fclones' hash cache. They find it as fclones does, so they pick the
 *     cache that fclones, started with the same environment, would use
 *     anyway; and in it they measure and remove only fclones' own files, by
 *     name, following no link.
 *   - PATH, in with-cache-lock, to find the command it becomes when that is
 *     named without a slash, as the shell that started it would have. A
 *     scheduled --system run names fclones by its absolute path.
 */
#include <stdio.h>
#include <string.h>

#include "commands.h"

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "require-apfs") == 0) {
        return require_apfs(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "with-cache-lock") == 0) {
        return with_cache_lock(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "clear-cache") == 0) {
        return clear_cache(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "apply") == 0) {
        return apply(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "prefilter") == 0) {
        return prefilter(argc - 2, argv + 2);
    }
    fputs("usage: apfs-dedupe-engine require-apfs SCOPE\n"
          "       apfs-dedupe-engine with-cache-lock --why FILE [--note FILE] -- COMMAND ARG...\n"
          "       apfs-dedupe-engine clear-cache\n"
          "       apfs-dedupe-engine apply [--apply --work-dir DIR] [--verbose]\n"
          "                                [--shared FILE] [--scan-seconds N]\n"
          "                                [--files-scanned N] < REPORT\n"
          "       apfs-dedupe-engine prefilter --scope DIR [--scope DIR]... --min SIZE\n"
          "                                    [--exclude GLOB]... --shared-out FILE\n",
          stderr);
    return 2;
}
