/*
 * Listing a directory with getattrlistbulk(2), which returns the metadata of
 * many entries per call and reads no file's data.
 *
 * With FSOPT_PACK_INVAL_ATTRS every requested attribute of the groups that
 * apply to an entry is packed, zero-filled where the volume has no value, so
 * a file record and a directory record each have one fixed layout: a file
 * carries no directory attributes and a directory no file attributes. The
 * returned attribute set says which values are real. Each attribute is
 * 4-byte aligned, in bit order within its group, with ATTR_CMN_ERROR first:
 *
 *   offset  common part, every record
 *        0  u32  record length
 *        4  u32  returned attribute set: common, volume, directory, file, extended
 *       24  u32  ATTR_CMN_ERROR
 *       28  i32  ATTR_CMN_NAME: offset of the name from this field
 *       32  u32                 length of the name, with its NUL
 *       36  i32  ATTR_CMN_DEVID
 *       40  u32  ATTR_CMN_OBJTYPE
 *       44  u32  ATTR_CMN_FLAGS
 *       48  u64  ATTR_CMN_FILEID
 *
 *       56  file:      u32 ATTR_FILE_LINKCOUNT, i64 ATTR_FILE_DATALENGTH,
 *                      u64 ATTR_CMNEXT_CLONEID, u32 ATTR_CMNEXT_CLONE_REFCNT
 *       56  directory: u32 ATTR_DIR_MOUNTSTATUS,
 *                      u64 ATTR_CMNEXT_CLONEID, u32 ATTR_CMNEXT_CLONE_REFCNT
 *
 * The kernel writes the records, but every length and offset in them is
 * checked against the record and the buffer before anything is read through
 * it, and values are copied out with memcpy, since an 8-byte value may sit at
 * a 4-byte boundary.
 */
#include "bulk.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <unistd.h>

#include "memory.h"

enum {
    HEAD_SIZE = 56,
    NAME_REF = 28,
    FILE_TAIL_SIZE = 24,
    DIR_TAIL_SIZE = 16,
};

static const uint64_t OPTIONS = FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS;

static uint32_t u32_at(const unsigned char *p) {
    uint32_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

static int32_t i32_at(const unsigned char *p) {
    int32_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

static uint64_t u64_at(const unsigned char *p) {
    uint64_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

static int64_t i64_at(const unsigned char *p) {
    int64_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

const char *entry_name(const struct listing *l, const struct entry *e) {
    return l->names + e->name_at;
}

void free_listing(struct listing *l) {
    free(l->entries);
    free(l->names);
    *l = (struct listing){0};
}

/* Appends the NAME_LEN bytes at NAME, cut at the first NUL, to L's names. */
static void add_name(struct listing *l, struct entry *e, const unsigned char *name,
                     size_t name_len) {
    const unsigned char *nul = memchr(name, '\0', name_len);
    if (nul != NULL) {
        name_len = (size_t)(nul - name);
    }
    if (l->names_capacity - l->names_len < name_len + 1) {
        l->names_capacity = (l->names_len + name_len + 1) * 2;
        l->names = grow_array(l->names, l->names_capacity, 1);
    }
    e->name_at = l->names_len;
    e->name_len = name_len;
    memcpy(l->names + l->names_len, name, name_len);
    l->names[l->names_len + name_len] = '\0';
    l->names_len += name_len + 1;
}

/* Decodes the LENGTH-byte record at R, already checked to hold the common part. */
static bool add_entry(struct listing *l, const unsigned char *r, uint32_t length) {
    uint32_t common = u32_at(r + 4);
    uint32_t dirs = u32_at(r + 12);
    uint32_t files = u32_at(r + 16);
    uint32_t ext = u32_at(r + 20);
    uint32_t error = u32_at(r + 24);
    int32_t name_off = i32_at(r + NAME_REF);
    uint32_t name_len = u32_at(r + NAME_REF + 4);

    /* The name must lie inside its own record. */
    int64_t name_start = (int64_t)NAME_REF + name_off;
    if (name_start < HEAD_SIZE || name_start > (int64_t)length ||
        name_len > length - (uint32_t)name_start) {
        return false;
    }

    if (l->count == l->capacity) {
        l->capacity = l->capacity == 0 ? 64 : l->capacity * 2;
        l->entries = grow_array(l->entries, l->capacity, sizeof *l->entries);
    }
    struct entry *e = &l->entries[l->count++];
    *e = (struct entry){
        .objtype = ENTRY_UNKNOWN,
        .dev = i32_at(r + 36),
        .ino = u64_at(r + 48),
        .flags = u32_at(r + 44),
        .size = -1,
    };
    add_name(l, e, r + name_start, name_len);

    bool known = (common & ATTR_CMN_OBJTYPE) && !((common & ATTR_CMN_ERROR) && error != 0);
    const unsigned char *tail = r + HEAD_SIZE;
    if (files != 0 && HEAD_SIZE + FILE_TAIL_SIZE <= length) {
        e->nlink = (files & ATTR_FILE_LINKCOUNT) ? u32_at(tail) : 0;
        e->size = (files & ATTR_FILE_DATALENGTH) ? i64_at(tail + 4) : -1;
        e->clone_id = u64_at(tail + 12);
        e->clone_refcnt = u32_at(tail + 20);
    } else if (dirs != 0 && HEAD_SIZE + DIR_TAIL_SIZE <= length) {
        e->mounted_on = (dirs & ATTR_DIR_MOUNTSTATUS) && (u32_at(tail) & DIR_MNTSTATUS_MNTPOINT);
        e->clone_id = u64_at(tail + 4);
        e->clone_refcnt = u32_at(tail + 12);
    } else {
        return true;
    }
    e->has_clone_id = (ext & ATTR_CMNEXT_CLONEID) != 0;
    e->has_clone_refcnt = (ext & ATTR_CMNEXT_CLONE_REFCNT) != 0;
    if (known) {
        e->objtype = (int)u32_at(r + 40);
    }
    return true;
}

int list_dir(const char *path, unsigned char *buf, struct listing *l) {
    l->count = 0;
    l->names_len = 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        return errno;
    }
    struct attrlist attrs = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID |
                      ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID,
        .dirattr = ATTR_DIR_MOUNTSTATUS,
        .fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH,
        .forkattr = ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_CLONE_REFCNT,
    };
    int result = 0;
    for (;;) {
        int n = getattrlistbulk(fd, &attrs, buf, BULK_BUFFER, OPTIONS);
        if (n < 0) {
            result = errno;
            break;
        }
        if (n == 0) {
            break;
        }
        size_t base = 0;
        for (int i = 0; i < n && result == 0; i++) {
            if (BULK_BUFFER - base < HEAD_SIZE) {
                result = EBADMSG;
                break;
            }
            uint32_t length = u32_at(buf + base);
            if (length < HEAD_SIZE || length > BULK_BUFFER - base ||
                !add_entry(l, buf + base, length)) {
                result = EBADMSG;
                break;
            }
            base += length;
        }
        if (result != 0) {
            break;
        }
    }
    close(fd);
    return result;
}
