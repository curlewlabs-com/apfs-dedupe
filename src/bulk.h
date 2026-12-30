/*
 * A directory's entries as getattrlistbulk(2) describes them: name, type,
 * device and inode, flags, and for a file its link count, size, clone id and
 * clone count, all read without opening any entry.
 */
#ifndef BULK_H
#define BULK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The buffer list_dir is given, one per caller that lists at the same time. */
#define BULK_BUFFER (256 * 1024)

/*
 * One entry. objtype is ENTRY_UNKNOWN when the kernel reported an error for
 * the entry instead of its attributes. clone_id and clone_refcnt are
 * meaningful only where has_clone_id and has_clone_refcnt say the volume
 * reported them; nlink is 0 and size -1 where it did not report those.
 */
struct entry {
    size_t name_at; /* offset of the name in the listing's names, NUL-terminated */
    size_t name_len;
    int objtype; /* ENTRY_FILE, ENTRY_DIR, another enum vtype value, or ENTRY_UNKNOWN */
    int32_t dev;
    uint64_t ino;
    uint32_t flags;
    bool mounted_on;
    uint32_t nlink;
    int64_t size;
    bool has_clone_id;
    uint64_t clone_id;
    bool has_clone_refcnt;
    uint32_t clone_refcnt;
};

/* VREG and VDIR of enum vtype in <sys/vnode.h>, which is not for user programs. */
#define ENTRY_FILE 1
#define ENTRY_DIR 2
#define ENTRY_UNKNOWN (-1)

struct listing {
    struct entry *entries;
    size_t count, capacity;
    char *names;
    size_t names_len, names_capacity;
};

/* The name of entry E of L. */
const char *entry_name(const struct listing *l, const struct entry *e);

/*
 * Replaces L's entries with those of the directory at PATH, read through
 * BUF, BULK_BUFFER bytes; returns 0, or the errno that stopped it. A symlink
 * at PATH is not followed, as fclones does not follow one. A record that does
 * not fit the layout asked for (it would read outside itself or the buffer)
 * stops the listing with EBADMSG, so the directory is treated as one that
 * cannot be listed.
 */
int list_dir(const char *path, unsigned char *buf, struct listing *l);

void free_listing(struct listing *l);

#endif
