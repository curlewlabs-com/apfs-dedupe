/*
 * Whether a file is protected against being replaced: a flag that makes it
 * immutable, append-only or undeletable, or an ACL entry that denies deleting
 * it. The apply never clears a flag or overrides an ACL, so it leaves such a
 * file, and a duplicate of such a canonical, as they are.
 */
#ifndef PROTECT_H
#define PROTECT_H

#include <stdbool.h>
#include <stdint.h>

#include "failure.h"
#include "path.h"

/* Whether FLAGS, a stat's st_flags, hold a flag that keeps the file as it is. */
bool locked_flags(uint32_t flags);

/*
 * Reads the ACL of FILE itself, not following a symlink at its end, and sets
 * *DENIED to whether an entry denies deleting it. Returns false, with F set,
 * if the ACL cannot be read.
 */
bool path_denies_delete(const struct path *file, bool *denied, struct failure *f);

/*
 * Sets *WHY to why the file open on FD is protected, its flags first and then
 * its ACL, or to NULL if it is not. Returns false, with F set, if its flags or
 * its ACL cannot be read.
 */
bool fd_protection(int fd, const char **why, struct failure *f);

#endif
