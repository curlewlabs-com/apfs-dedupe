/*
 * Whether a file is protected against being replaced.
 *
 * The flags: user or system immutable and append-only, and SF_NOUNLINK. A
 * swap would be refused for any of them, and so would removing a clone that
 * inherited them.
 *
 * The ACL: any entry that denies delete counts, whoever it names. Working out
 * whether it covers the account running the apply would mean resolving group
 * membership, and an entry covering anyone makes the file one to leave alone.
 * A file with no extended ACL reads as ENOENT, which is not a failure. An
 * entry whose tag or permission set cannot be read is passed over, as
 * lib/apfs_syscalls.py passed it over.
 */
#include "protect.h"

#include <errno.h>
#include <stddef.h>
#include <sys/acl.h>
#include <sys/stat.h>

static const uint32_t LOCKED_FLAGS =
    UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK;

bool locked_flags(uint32_t flags) { return (flags & LOCKED_FLAGS) != 0; }

static bool acl_denies_delete(acl_t acl) {
    acl_entry_t entry;
    int which = ACL_FIRST_ENTRY;
    while (acl_get_entry(acl, which, &entry) == 0) {
        which = ACL_NEXT_ENTRY;
        acl_tag_t tag;
        acl_permset_t permset;
        if (acl_get_tag_type(entry, &tag) == 0 && tag == ACL_EXTENDED_DENY &&
            acl_get_permset(entry, &permset) == 0 && acl_get_perm_np(permset, ACL_DELETE) == 1) {
            return true;
        }
    }
    return false;
}

/* Sets *DENIED from ACL, which a call returned with errno set when it is NULL. */
static bool acl_result(acl_t acl, bool *denied, struct failure *f) {
    if (acl == NULL) {
        if (errno == ENOENT) {
            *denied = false;
            return true;
        }
        *f = failure_of(errno);
        return false;
    }
    *denied = acl_denies_delete(acl);
    acl_free(acl);
    return true;
}

bool path_denies_delete(const struct path *file, bool *denied, struct failure *f) {
    return acl_result(acl_get_link_np(file->bytes, ACL_TYPE_EXTENDED), denied, f);
}

bool fd_protection(int fd, const char **why, struct failure *f) {
    struct stat st;
    if (fstat(fd, &st) != 0) {
        *f = failure_of(errno);
        return false;
    }
    if (locked_flags(st.st_flags)) {
        *why = "immutable or undeletable";
        return true;
    }
    bool denied;
    if (!acl_result(acl_get_fd_np(fd, ACL_TYPE_EXTENDED), &denied, f)) {
        return false;
    }
    *why = denied ? "an ACL entry denies deleting it" : NULL;
    return true;
}
