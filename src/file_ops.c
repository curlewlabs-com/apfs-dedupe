/*
 * The file-system calls a swap is made of.
 *
 * Every descriptor is opened close-on-exec, and every name opened in a
 * directory descriptor with O_NOFOLLOW and O_NONBLOCK: a name that has
 * become a fifo since it was looked at must not hold the run, its scope lock
 * and its pending swaps while it waits for a writer. The non-blocking flag
 * changes nothing for a regular file, and the checks on the opened
 * descriptor turn anything else away. The parent directory is opened with
 * O_NOFOLLOW_ANY, and so is the canonical, with O_NONBLOCK as well, so
 * neither follows a symlink in any component. The clone is made from the
 * canonical's descriptor, so it is of the file that was opened, whatever is
 * at its name by then.
 *
 * A failed open, openat or fstatat names the name it was given; a failed
 * call on a descriptor, fclonefileat, fcopyfile, the creation time's get and
 * set, and renameatx_np name nothing.
 *
 * The metadata copy: fcopyfile carries the mode, owner, flags, the access and
 * modification times and the extended attributes, but not one the system
 * keeps to itself: the clone has whatever the system gave it, and fcopyfile
 * reports success all the same, as for com.apple.provenance in a run without
 * root, which can be neither removed nor set. Its attribute pass
 * skips com.apple.quarantine, in clearing the destination's and in copying
 * the source's, and the quarantine library then gives the clone the source's
 * record with its time and agent rewritten, or nothing when the source has
 * none, which leaves the clone the canonical's. So the source's quarantine
 * bytes are set on the clone as they are, or the clone's removed when the
 * source has none, with owner-write added to the clone's mode for that step
 * alone if the mode lacks it. Of the ACL it carries only the entries not marked
 * inherited, keeping the destination's inherited ones, and the clone, made in
 * the work directory, has none: so the source's ACL is then set on the clone
 * whole, inherited entries and their marks included. Whether that took is not
 * judged here: the clone's ACL is read back, as its owner, group and mode are
 * (swap.c), which also catches an fcopyfile that reported success for writes
 * it could not make. fcopyfile does not carry the creation time, and a clone
 * starts with its source's. So the creation time is read from the source and
 * set on the clone afterwards: a modification time set earlier than the
 * creation time moves the creation time back to it. The read returns a 32-bit
 * length and then the timespec, which the set takes back as it is; a length
 * other than the whole record fails with EIO.
 * Only EACCES or EPERM from the set is a refusal to set times.
 *
 * Comparing bytes reads both files from the start, a MiB of each in turn,
 * into two buffers allocated once; a read the other file does not match in
 * length or bytes ends it, as two empty reads do. A read interrupted by a
 * signal is retried.
 */
#include "file_ops.h"

#include <copyfile.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/attr.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "memory.h"

bool open_parent_dir(const struct path *file, int *fd, struct failure *f) {
    size_t end = file->len;
    while (end > 0 && file->bytes[end - 1] != '/') {
        end--;
    }
    size_t head = end;
    while (head > 0 && file->bytes[head - 1] == '/') {
        head--;
    }
    /* A head of slashes alone is the root, kept whole. */
    size_t len = head == 0 ? end : head;
    const char *name = file->bytes;
    if (len == 0) {
        name = ".";
        len = 1;
    }
    char *parent = alloc_array(len + 1, 1);
    memcpy(parent, name, len);
    parent[len] = '\0';
    *fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    int error = errno;
    free(parent);
    if (*fd < 0) {
        /* The parent is the start of FILE's bytes, or ".", either of which outlives the failure. */
        *f = failure_named(error, name, len);
        return false;
    }
    return true;
}

bool open_in(int dirfd, const char *name, int flags, int *fd, struct failure *f) {
    *fd = openat(dirfd, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (*fd < 0) {
        *f = failure_named(errno, name, strlen(name));
        return false;
    }
    return true;
}

bool open_canonical(const struct path *canonical, int *fd, struct failure *f) {
    *fd = open(canonical->bytes, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC);
    if (*fd < 0) {
        *f = failure_named(errno, canonical->bytes, canonical->len);
        return false;
    }
    return true;
}

bool clone_into(int canonical_fd, int work_fd, const char *name, struct failure *f) {
    if (fclonefileat(canonical_fd, work_fd, name, 0) != 0) {
        *f = failure_of(errno);
        return false;
    }
    return true;
}

static const char QUARANTINE[] = "com.apple.quarantine";

/* Gives DST_FD SRC_FD's quarantine attribute as its bytes are, or none if it has none. */
static bool copy_quarantine(int src_fd, int dst_fd, struct failure *f) {
    ssize_t size = fgetxattr(src_fd, QUARANTINE, NULL, 0, 0, 0);
    if (size < 0 && errno == ENOATTR) {
        if (fremovexattr(dst_fd, QUARANTINE, 0) != 0 && errno != ENOATTR) {
            *f = (struct failure){.error = errno,
                                  .context = "cannot remove the quarantine attribute"};
            return false;
        }
        return true;
    }
    if (size < 0) {
        *f = failure_of(errno);
        return false;
    }
    /*
     * A capacity of 0 would ask the size again, so the read gets one byte more
     * than the size: never 0, and a record grown past it fails with ERANGE.
     */
    char *bytes = alloc_array((size_t)size + 1, 1);
    ssize_t got = fgetxattr(src_fd, QUARANTINE, bytes, (size_t)size + 1, 0, 0);
    bool ok = got >= 0;
    if (!ok) {
        *f = failure_of(errno);
    } else if (fsetxattr(dst_fd, QUARANTINE, bytes, (size_t)got, 0, 0) != 0) {
        *f = (struct failure){.error = errno, .context = "cannot set the quarantine attribute"};
        ok = false;
    }
    free(bytes);
    return ok;
}

/*
 * The creation time as getattrlist returns it: the record's length, then the
 * time at byte 4, where a struct timespec is not aligned, so both are copied
 * out rather than read in place.
 */
enum { CRTIME_RECORD = sizeof(uint32_t) + sizeof(struct timespec) };

bool copy_metadata(int src_fd, int dst_fd, bool *times_denied, struct failure *f) {
    *times_denied = false;
    if (fcopyfile(src_fd, dst_fd, NULL, COPYFILE_METADATA) != 0) {
        *f = failure_of(errno);
        return false;
    }
    /*
     * The clone now has the duplicate's mode, and macOS refuses an attribute's
     * set or removal on a file without owner-write.
     */
    struct stat st;
    if (fstat(dst_fd, &st) != 0) {
        *f = failure_of(errno);
        return false;
    }
    bool lent = (st.st_mode & S_IWUSR) == 0;
    if (lent && fchmod(dst_fd, (st.st_mode & ALLPERMS) | S_IWUSR) != 0) {
        *f = failure_of(errno);
        return false;
    }
    if (!copy_quarantine(src_fd, dst_fd, f)) {
        return false;
    }
    if (lent && fchmod(dst_fd, st.st_mode & ALLPERMS) != 0) {
        *f = failure_of(errno);
        return false;
    }
    acl_t acl = acl_get_fd_np(src_fd, ACL_TYPE_EXTENDED);
    if (acl != NULL) {
        (void)acl_set_fd_np(dst_fd, acl, ACL_TYPE_EXTENDED);
        acl_free(acl);
    } else if (errno != ENOENT) {
        *f = failure_of(errno);
        return false;
    }
    struct attrlist attrs = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_CRTIME};
    unsigned char record[CRTIME_RECORD];
    if (fgetattrlist(src_fd, &attrs, record, sizeof record, 0) != 0) {
        *f = failure_of(errno);
        return false;
    }
    uint32_t length;
    memcpy(&length, record, sizeof length);
    if (length != sizeof record) {
        *f = (struct failure){.error = EIO, .text = "cannot read the creation time"};
        return false;
    }
    struct timespec crtime;
    memcpy(&crtime, record + sizeof length, sizeof crtime);
    if (fsetattrlist(dst_fd, &attrs, &crtime, sizeof crtime, 0) != 0) {
        *times_denied = errno == EACCES || errno == EPERM;
        *f = (struct failure){.error = errno, .context = "cannot set the creation time"};
        return false;
    }
    return true;
}

bool exchange(int from_dirfd, const char *from_name, int to_dirfd, const char *to_name,
              struct failure *f) {
    if (renameatx_np(from_dirfd, from_name, to_dirfd, to_name, RENAME_SWAP) != 0) {
        *f = failure_of(errno);
        return false;
    }
    return true;
}

enum { COMPARE_BYTES = 1 << 20 };

static bool read_some(int fd, char *buf, ssize_t *got, struct failure *f) {
    do {
        *got = read(fd, buf, COMPARE_BYTES);
    } while (*got < 0 && errno == EINTR);
    if (*got < 0) {
        *f = failure_of(errno);
        return false;
    }
    return true;
}

bool same_content(int a, int b, bool *same, struct failure *f) {
    static char *buf_a, *buf_b;
    struct stat sa, sb;
    if (fstat(a, &sa) != 0 || fstat(b, &sb) != 0) {
        *f = failure_of(errno);
        return false;
    }
    if (sa.st_size != sb.st_size) {
        *same = false;
        return true;
    }
    if (lseek(a, 0, SEEK_SET) < 0 || lseek(b, 0, SEEK_SET) < 0) {
        *f = failure_of(errno);
        return false;
    }
    if (buf_a == NULL) {
        buf_a = alloc_array(COMPARE_BYTES, 1);
        buf_b = alloc_array(COMPARE_BYTES, 1);
    }
    for (;;) {
        ssize_t got_a, got_b;
        if (!read_some(a, buf_a, &got_a, f) || !read_some(b, buf_b, &got_b, f)) {
            return false;
        }
        if (got_a != got_b || memcmp(buf_a, buf_b, (size_t)got_a) != 0) {
            *same = false;
            return true;
        }
        if (got_a == 0) {
            *same = true;
            return true;
        }
    }
}

/* Reads FD's ACL into *BYTES and *SIZE, in its external form, or NULL and 0 if it has none. */
static bool acl_bytes(int fd, char **bytes, ssize_t *size, struct failure *f) {
    *bytes = NULL;
    *size = 0;
    acl_t acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED);
    if (acl == NULL) {
        if (errno == ENOENT) {
            return true;
        }
        *f = failure_of(errno);
        return false;
    }
    *size = acl_size(acl);
    bool ok = *size >= 0;
    if (ok) {
        *bytes = alloc_array((size_t)*size, 1);
        ok = acl_copy_ext_native(*bytes, acl, *size) == *size;
    }
    if (!ok) {
        *f = failure_of(errno);
    }
    acl_free(acl);
    return ok;
}

bool same_acl(int a, int b, bool *same, struct failure *f) {
    char *bytes_a, *bytes_b;
    ssize_t size_a, size_b;
    if (!acl_bytes(a, &bytes_a, &size_a, f)) {
        free(bytes_a);
        return false;
    }
    bool ok = acl_bytes(b, &bytes_b, &size_b, f);
    *same =
        ok && size_a == size_b && (size_a == 0 || memcmp(bytes_a, bytes_b, (size_t)size_a) == 0);
    free(bytes_b);
    free(bytes_a);
    return ok;
}

static void id_from(const struct stat *st, struct file_id *id) {
    *id = (struct file_id){.ino = st->st_ino, .mtime = st->st_mtimespec, .size = st->st_size};
}

bool file_id_at(int dirfd, const char *name, bool *present, struct file_id *id, struct failure *f) {
    struct stat st;
    if (fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno == ENOENT) {
            *present = false;
            return true;
        }
        *f = failure_named(errno, name, strlen(name));
        return false;
    }
    *present = true;
    id_from(&st, id);
    return true;
}

bool file_id_of(int fd, struct file_id *id, struct failure *f) {
    struct stat st;
    if (fstat(fd, &st) != 0) {
        *f = failure_of(errno);
        return false;
    }
    id_from(&st, id);
    return true;
}

bool same_file_id(const struct file_id *a, const struct file_id *b) {
    return a->ino == b->ino && a->mtime.tv_sec == b->mtime.tv_sec &&
           a->mtime.tv_nsec == b->mtime.tv_nsec && a->size == b->size;
}
