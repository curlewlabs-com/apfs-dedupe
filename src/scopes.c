/*
 * Whether the prefilter can walk the scopes it is given: each must be a path
 * a line of fclones' stdin can carry, since every path offered starts with
 * one, and a directory that can be listed, and all must be on one volume.
 *
 * Scopes that are one directory, or one inside another, under any spelling,
 * are left to the plain scan, which gives fclones each as its own root. The
 * walk cannot take them: an inner scope reached only through the outer walk
 * is never reached when a directory between them can be entered but not
 * listed; walked as given, two spellings record each file twice, so a file
 * forms a clone set with itself; and collapsed to one spelling, an --exclude
 * that tells the spellings apart would select other files than fclones does
 * from the scopes as given. The same text given twice is one scope.
 *
 * A directory can have several spellings: a firmlink (/Users and
 * /System/Volumes/Data/Users), a different case on a case-insensitive volume,
 * a symlink above it. Each spelling reaches the same directory, so overlap is
 * decided by identity: one scope overlaps another when its device and inode
 * are those of the other or of a directory above the other, found through
 * "..". On a case-sensitive volume two directories whose names differ only in
 * case are two directories, and do not overlap.
 */
#include "scopes.h"

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "bulk.h"
#include "memory.h"
#include "walk.h"

struct identity {
    dev_t dev;
    ino_t ino;
};

/* The identities of the directory at PATH and of each above it, up to the root; or false. */
static bool ancestors(const char *path, struct identity **ids, size_t *count, int *error) {
    *ids = NULL;
    *count = 0;
    int fd = open(path, O_SEARCH | O_CLOEXEC);
    while (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0) {
            *error = errno;
            close(fd);
            return false;
        }
        if (*count > 0 && (*ids)[*count - 1].dev == st.st_dev &&
            (*ids)[*count - 1].ino == st.st_ino) {
            close(fd);
            return true;
        }
        *ids = grow_array(*ids, *count + 1, sizeof **ids);
        (*ids)[(*count)++] = (struct identity){st.st_dev, st.st_ino};
        int up = openat(fd, "..", O_SEARCH | O_CLOEXEC);
        close(fd);
        fd = up;
    }
    *error = errno;
    return false;
}

static bool holds(const struct identity *ids, size_t count, struct identity id) {
    for (size_t i = 0; i < count; i++) {
        if (ids[i].dev == id.dev && ids[i].ino == id.ino) {
            return true;
        }
    }
    return false;
}

struct scope_check check_scopes(char *const *scopes, size_t count) {
    unsigned char *buf = alloc_array(BULK_BUFFER, 1);
    struct listing l = {0};
    struct scope_check result = {SCOPES_OK, NULL, NULL, 0, NULL, 0};
    dev_t dev = 0;
    bool two_volumes = false;
    for (size_t i = 0; i < count && result.problem == SCOPES_OK; i++) {
        struct stat st;
        if (!describable(scopes[i], strlen(scopes[i]))) {
            result = (struct scope_check){SCOPE_NOT_DESCRIBABLE, scopes[i], NULL, 0, NULL, 0};
        } else if (lstat(scopes[i], &st) != 0) {
            result = (struct scope_check){SCOPE_UNLISTABLE, scopes[i], NULL, errno, NULL, 0};
        } else {
            two_volumes = two_volumes || (i > 0 && st.st_dev != dev);
            dev = st.st_dev;
            int error = list_dir(scopes[i], buf, &l);
            if (error != 0) {
                result = (struct scope_check){SCOPE_UNLISTABLE, scopes[i], NULL, error, NULL, 0};
            }
        }
    }
    free_listing(&l);
    free(buf);
    if (result.problem != SCOPES_OK) {
        return result;
    }
    if (two_volumes) {
        return (struct scope_check){SCOPES_ON_TWO_VOLUMES, NULL, NULL, 0, NULL, 0};
    }

    /* Each scope once, without trailing slashes ("/" stays), in the order given. */
    char **distinct = alloc_array(count, sizeof *distinct);
    size_t n = 0;
    for (size_t i = 0; i < count; i++) {
        size_t len = strlen(scopes[i]);
        while (len > 1 && scopes[i][len - 1] == '/') {
            len--;
        }
        bool seen = false;
        for (size_t k = 0; k < n && !seen; k++) {
            seen = strlen(distinct[k]) == len && memcmp(distinct[k], scopes[i], len) == 0;
        }
        if (!seen) {
            distinct[n] = alloc_array(len + 1, 1);
            memcpy(distinct[n], scopes[i], len);
            distinct[n++][len] = '\0';
        }
    }
    result.accepted = distinct;
    result.accepted_count = n;
    if (n < 2) {
        return result;
    }
    struct identity **ids = alloc_array(n, sizeof *ids);
    size_t *id_count = alloc_array(n, sizeof *id_count);
    for (size_t i = 0; i < n; i++) {
        int error = 0;
        if (!ancestors(distinct[i], &ids[i], &id_count[i], &error)) {
            return (struct scope_check){SCOPE_UNRESOLVABLE, distinct[i], NULL, error, NULL, 0};
        }
        for (size_t k = 0; k < i; k++) {
            if (holds(ids[i], id_count[i], ids[k][0]) || holds(ids[k], id_count[k], ids[i][0])) {
                return (struct scope_check){SCOPES_OVERLAP, distinct[i], distinct[k], 0, NULL, 0};
            }
        }
    }
    return result;
}
