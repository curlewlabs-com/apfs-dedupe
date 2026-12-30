/*
 * The apply's private work directory, which holds each clone before its swap
 * and each displaced file after it: creating it, opening it and checking that
 * it is closed to everyone else, counting what is in it, and naming what the
 * apply makes in it.
 */
#ifndef WORK_DIR_H
#define WORK_DIR_H

#include <stdbool.h>
#include <stddef.h>

#include "failure.h"

/*
 * Creates the directory at PATH if it is not there, mode 0700, and opens it
 * into *FD, refusing a symlink anywhere in PATH. Returns false, with F set and
 * nothing left open, if it cannot be made or opened, or if it is not owned by
 * this user with no access for anyone else and no ACL entry.
 */
bool open_work_dir(const char *path, int *fd, struct failure *f);

/* Counts the entries of the directory open on FD into *COUNT. */
bool count_entries(int fd, size_t *count, struct failure *f);

/* The size of a name new_work_name writes, its NUL included. */
enum { WORK_NAME_SIZE = 45 };

/*
 * Writes into NAME a new name for a file the apply makes in the work
 * directory: ".apfsdedupe-" and 32 random hex digits, which no two runs
 * share and which a person reading the directory can tell for the apply's.
 */
void new_work_name(char name[WORK_NAME_SIZE]);

#endif
