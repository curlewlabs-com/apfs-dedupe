/*
 * The engine's subcommands. Each takes the arguments after its own name and
 * returns the process exit status.
 */
#ifndef COMMANDS_H
#define COMMANDS_H

int require_apfs(int argc, char **argv);
int with_cache_lock(int argc, char **argv);
int clear_cache(int argc, char **argv);
int apply(int argc, char **argv);
int prefilter(int argc, char **argv);

#endif
