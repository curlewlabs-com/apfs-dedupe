/*
 * apfs-dedupe-engine: the compiled part of apfs-dedupe. apfs-dedupe.sh and
 * install-daily.sh run it, one subcommand for each step they hand to it.
 *
 * It trusts nothing about where it was started from: it reads no file beside
 * itself and no environment variable, so the same build behaves the same
 * wherever it is installed and whoever starts it.
 */
#include <stdio.h>
#include <string.h>

#include "commands.h"

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "require-apfs") == 0) {
        return require_apfs(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "groups") == 0) {
        return groups(argc - 2, argv + 2);
    }
    fputs("usage: apfs-dedupe-engine require-apfs SCOPE\n"
          "       apfs-dedupe-engine groups [--shared FILE]\n",
          stderr);
    return 2;
}
