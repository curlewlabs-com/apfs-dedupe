/*
 * The apply's private work directory.
 *
 * Clones and displaced files wait here rather than beside the duplicate, so
 * that tools watching the tree never see one: a displaced file waits a while,
 * and `git status` reading it as untracked would fail a clean checkout. It
 * must be the user's and closed to everyone else, because a root run moves
 * other users' files through it. Mode bits are not the whole answer: an ACL
 * entry, set on it or inherited from its parent when it was made, can let
 * another user add, rename or remove entries in a 0700 directory. One with any
 * entry is refused and left as it is; the apply does not clear ACLs.
 *
 * The owner, the mode and the ACL come from one fgetattrlist, so the three
 * describe the same moment. The record is read as lib/apfs_syscalls.py read
 * it, nothing past what the kernel says it filled: the length; the returned
 * attribute set (five words), which must include the owner and the mode; the
 * owner and the mode; and, if the set includes the security record, its
 * reference, then the record, a kauth_filesec whose ACL entry count follows a
 * magic number and two GUIDs. A record whose header does not lie whole within
 * what was filled cannot be read as complete, and is refused. A record with
 * another magic number counts as an ACL; only an entry count of 0 or
 * KAUTH_FILESEC_NOACL means none. No security record at all means no ACL: a
 * filesystem without ACLs leaves it out too, but the apply runs only on APFS,
 * which has them, and on any other volume nothing passes through here.
 */
#include "work_dir.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
/* Before sys/kauth.h, which defines the KAUTH_FILESEC constants only after it. */
#include <sys/acl.h>
#include <sys/attr.h>
#include <sys/kauth.h>
#include <sys/stat.h>
#include <unistd.h>

#include "file_ops.h"
#include "path.h"

enum privacy { PRIVATE, NOT_COMPLETE, NOT_PRIVATE, HAS_ACL };

static uint32_t word_at(const unsigned char *buf, size_t at) {
    uint32_t w;
    memcpy(&w, buf + at, sizeof w);
    return w;
}

/* Reads the directory open on FD; returns false, with F set, if the read fails. */
static bool read_privacy(int fd, enum privacy *seen, struct failure *f) {
    const uint32_t needed = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_OWNERID | ATTR_CMN_ACCESSMASK;
    struct attrlist attrs = {.bitmapcount = ATTR_BIT_MAP_COUNT,
                             .commonattr = needed | ATTR_CMN_EXTENDED_SECURITY};
    unsigned char buf[4096];
    if (fgetattrlist(fd, &attrs, buf, sizeof buf, 0) != 0) {
        *f = failure_of(errno);
        return false;
    }
    *seen = NOT_COMPLETE;
    uint32_t filled = word_at(buf, 0);
    if (filled < 32 || filled > sizeof buf) {
        return true;
    }
    uint32_t returned = word_at(buf, 4);
    if ((returned & needed) != needed) {
        return true;
    }
    uint32_t owner = word_at(buf, 24);
    uint32_t mode = word_at(buf, 28);
    bool has_acl = false;
    if ((returned & ATTR_CMN_EXTENDED_SECURITY) != 0) {
        if (filled < 40) {
            return true;
        }
        int64_t start = 32 + (int64_t)(int32_t)word_at(buf, 32);
        uint32_t length = word_at(buf, 36);
        /* The magic, two GUIDs, then the ACL's entry count and flags. */
        const uint32_t header = 4 + 32 + 4 + 4;
        if (length < header || start < 40 || start + length > filled) {
            return true;
        }
        uint32_t magic = word_at(buf, (size_t)start);
        uint32_t count = word_at(buf, (size_t)start + 36);
        has_acl = magic != KAUTH_FILESEC_MAGIC || (count != 0 && count != KAUTH_FILESEC_NOACL);
    }
    if (owner != geteuid() || (mode & 077) != 0) {
        *seen = NOT_PRIVATE;
    } else {
        *seen = has_acl ? HAS_ACL : PRIVATE;
    }
    return true;
}

/*
 * The directory is made and opened through its parent's descriptor, opened
 * refusing a symlink anywhere, so that a symlinked ancestor is refused before
 * anything is made at its target. A failure names PATH whole, whichever
 * component it came from. A PATH ending in a slash has an empty last
 * component, which fails.
 */
bool open_work_dir(const char *path, int *fd, struct failure *f) {
    size_t len = strlen(path);
    int parent_fd;
    if (!open_parent_dir(&(struct path){path, len}, &parent_fd, f)) {
        f->name = path;
        f->name_len = len;
        return false;
    }
    const char *slash = strrchr(path, '/');
    const char *name = slash == NULL ? path : slash + 1;
    if (mkdirat(parent_fd, name, 0700) != 0 && errno != EEXIST) {
        *fd = -1;
    } else {
        /* O_NOFOLLOW would fail with ENOTDIR on a symlink opened with O_DIRECTORY. */
        *fd = openat(parent_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
    }
    int error = errno;
    close(parent_fd);
    if (*fd < 0) {
        *f = failure_named(error, path, len);
        return false;
    }
    enum privacy seen;
    if (!read_privacy(*fd, &seen, f)) {
        close(*fd);
        return false;
    }
    static const char *const refusals[] = {
        [NOT_COMPLETE] = "cannot read the work directory's owner, mode and ACL as a whole",
        [NOT_PRIVATE] = "work directory is not private to this user",
        [HAS_ACL] = ("work directory has ACL entries, which can open it to other users; inspect "
                     "this directory's ACL (ls -led) and have it corrected, then run again"),
    };
    if (seen != PRIVATE) {
        close(*fd);
        *f =
            (struct failure){.error = EPERM, .text = refusals[seen], .name = path, .name_len = len};
        return false;
    }
    return true;
}

bool count_entries(int fd, size_t *count, struct failure *f) {
    int copy = dup(fd);
    if (copy < 0) {
        *f = failure_of(errno);
        return false;
    }
    DIR *dir = fdopendir(copy);
    if (dir == NULL) {
        *f = failure_of(errno);
        close(copy);
        return false;
    }
    rewinddir(dir);
    *count = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (entry == NULL) {
            break;
        }
        if (strcmp(entry->d_name, ".") != 0 && strcmp(entry->d_name, "..") != 0) {
            (*count)++;
        }
    }
    int error = errno;
    closedir(dir);
    if (error != 0) {
        *f = failure_of(error);
        return false;
    }
    return true;
}

void new_work_name(char name[WORK_NAME_SIZE]) {
    unsigned char random[16];
    arc4random_buf(random, sizeof random);
    memcpy(name, ".apfsdedupe-", 12);
    for (size_t i = 0; i < sizeof random; i++) {
        snprintf(name + 12 + 2 * i, 3, "%02x", random[i]);
    }
}
