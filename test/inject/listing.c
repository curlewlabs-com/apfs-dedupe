/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, makes a
 * directory listing report an entry without its type, as getattrlistbulk
 * does for an entry it could not describe, which no file the test can make
 * gives on demand.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   unknown-type   names, one per line. The real getattrlistbulk runs, and
 *                  in each record it returns for one of these names the
 *                  object-type bit of the returned attribute set is
 *                  cleared, so the record says it holds no type. Nothing
 *                  else in the buffer changes.
 *
 * The records are read in the layout the engine asks for (src/bulk.c): the
 * returned attribute set first, the error next, then the name's reference.
 */
#include <stdint.h>
#include <string.h>
#include <sys/attr.h>

#include "inject.h"

enum { RETURNED_AT = 4, NAME_REF_AT = 28 };

static int getattrlistbulk_as_set(int dirfd, void *attrs, void *buf, size_t size,
                                  uint64_t options) {
    int n = getattrlistbulk(dirfd, attrs, buf, size, options);
    unsigned char *record = buf;
    for (int i = 0; i < n; i++) {
        uint32_t length;
        int32_t name_off;
        memcpy(&length, record, sizeof length);
        memcpy(&name_off, record + NAME_REF_AT, sizeof name_off);
        const char *name = (const char *)record + NAME_REF_AT + name_off;
        if (state_has_line("unknown-type", name)) {
            uint32_t common;
            memcpy(&common, record + RETURNED_AT, sizeof common);
            common &= ~(uint32_t)ATTR_CMN_OBJTYPE;
            memcpy(record + RETURNED_AT, &common, sizeof common);
        }
        record += length;
    }
    return n;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(int, void *, void *, size_t, uint64_t);
    int (*replacee)(int, void *, void *, size_t, uint64_t);
} interpose_getattrlistbulk = {getattrlistbulk_as_set, getattrlistbulk};
