/*
 * The file-system calls a swap is made of. The duplicate is reached by a
 * name in its parent directory's descriptor and the clone by a name in the
 * work directory's; the canonical is opened once by its path, refusing a
 * symlink in any component, and used by its descriptor after. No path is
 * resolved again, so a component swapped for a symlink cannot redirect a
 * call. Which failures name a file is in file_ops.c.
 */
#ifndef FILE_OPS_H
#define FILE_OPS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <time.h>

#include "failure.h"
#include "path.h"

/*
 * What a settlement recognizes a file by: its inode, modification time and
 * size. A swap changes the ctime, so the ctime cannot be part of it.
 */
struct file_id {
    ino_t ino;
    struct timespec mtime;
    off_t size;
};

/*
 * Opens FILE's parent directory into *FD, refusing a symlink in any
 * component. The parent is FILE up to its last slash, without the slashes
 * before it unless it is all slashes, and "." if FILE has no slash.
 */
bool open_parent_dir(const struct path *file, int *fd, struct failure *f);

/* Opens NAME in DIRFD with FLAGS into *FD, refusing a symlink at NAME itself. */
bool open_in(int dirfd, const char *name, int flags, int *fd, struct failure *f);

/* Opens CANONICAL for reading into *FD, refusing a symlink in any component. */
bool open_canonical(const struct path *canonical, int *fd, struct failure *f);

/* Clones the file open on CANONICAL_FD to NAME in WORK_FD. */
bool clone_into(int canonical_fd, int work_fd, const char *name, struct failure *f);

/*
 * Gives DST_FD the metadata of SRC_FD: mode, owner, flags, times,
 * extended attributes and ACL, and then the creation time. The owner, group,
 * mode and ACL can be left unset with true returned, so a caller reads them
 * back. Sets *TIMES_DENIED
 * when it fails because setting the creation time was refused, which is how
 * an ACL entry just copied onto DST that denies changing its attributes shows.
 */
bool copy_metadata(int src_fd, int dst_fd, bool *times_denied, struct failure *f);

/* Sets *SAME to whether the files open on A and B have the same ACL, or both have none. */
bool same_acl(int a, int b, bool *same, struct failure *f);

/* Exchanges FROM_NAME in FROM_DIRFD with TO_NAME in TO_DIRFD, atomically. */
bool exchange(int from_dirfd, const char *from_name, int to_dirfd, const char *to_name,
              struct failure *f);

/* Sets *SAME to whether the files open on A and B hold the same bytes now. */
bool same_content(int a, int b, bool *same, struct failure *f);

/*
 * Sets *ID to the id of whatever NAME in DIRFD is now, not following a
 * symlink, and *PRESENT to whether there is anything there.
 */
bool file_id_at(int dirfd, const char *name, bool *present, struct file_id *id, struct failure *f);

/* Sets *ID from the file open on FD. */
bool file_id_of(int fd, struct file_id *id, struct failure *f);

/* Whether A and B are the same id. */
bool same_file_id(const struct file_id *a, const struct file_id *b);

#endif
