/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, gives a test
 * the moments between the engine's file-system calls and the file states and
 * failures no test can make on demand.
 *
 * Replaced: lstat, fstat, fstatat, open, openat, read, unlinkat, flock,
 * readdir, fgetattrlist, fsetattrlist, fcopyfile, fchown, fchmodx_np,
 * fchmod, fclonefileat, renameatx_np, acl_get_fd_np, acl_set_fd_np,
 * fsetxattr, fgetxattr, pthread_create.
 * fchown, fchmodx_np and fchmod are the calls fcopyfile makes to
 * set a file's owner, group and mode (fchmodx_np sets the group and the mode
 * as well as the ACL), and it reports success whether or not they worked.
 * fsetxattr is taken only for com.apple.quarantine, and every other
 * attribute goes straight through: fcopyfile sets the others on the clone
 * first, as many as the file has, and the system adds attributes of its own
 * to some files a process makes and not others, so a count over them all
 * would differ from Mac to Mac. fsetattrlist is taken only for a list that
 * names the creation time alone, for the same reason: fcopyfile sets the
 * clone's other times with it, in as many calls as its release makes.
 * fgetxattr is taken only for a size query of com.apple.quarantine, no
 * buffer and no capacity, the call the engine makes before it reads the
 * record: fcopyfile and the quarantine library read attributes in ways a
 * release may change, and a case that counts these calls sees one of theirs
 * as a second call, so it fails rather than passing by mistake.
 *
 * pthread_create fails with EAGAIN and starts nothing, so the engine runs
 * on its main thread alone: the counts, the hook and its call numbers here
 * assume one thread, and an engine whose pool has no threads makes its
 * calls one at a time, in the order one thread makes them (src/pool.c).
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   hook, hook-on      the hook, as inject.h describes it, on any of them.
 *                      NAME is the path or name the call was given; for a
 *                      call given a descriptor, the path the descriptor is
 *                      open on (fcntl F_GETPATH), or "-" if it has none; for
 *                      fcopyfile, the destination's; for fclonefileat, the
 *                      clone's name; for readdir, "-".
 *   FUNCTION-errno     an errno, for any FUNCTION above: while the file is
 *                      there, each call of FUNCTION fails with it and does
 *                      nothing. A hook that writes the file before the call
 *                      it picks and removes it after fails that one call.
 *   dataless           paths, one per line. A successful lstat of one of them,
 *                      or fstat of a descriptor open on one, adds SF_DATALESS
 *                      to st_flags, as for a file whose bytes a cloud
 *                      provider has evicted, which only a signed-in cloud
 *                      account can make for real.
 *   compressed         paths, one per line, as dataless but adding
 *                      UF_COMPRESSED, which no command here sets on a file
 *                      the test can also give a clone of its own.
 *   plain              paths, one per line, as dataless but clearing
 *                      UF_COMPRESSED, so a compressed file reads as plain.
 *   theirs             paths, one per line. A successful fstat of a
 *                      descriptor open on one of them reports the next uid
 *                      as its owner, as for another account's file, which
 *                      only root could make for real.
 *   getattrlist-reply  hex digits: fgetattrlist succeeds and fills the
 *                      caller's buffer with these bytes, not the kernel's
 *                      record, so a test can hand the engine a record no
 *                      filesystem writes.
 */
#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/attr.h>
#include <sys/clonefile.h>
#include <sys/file.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "inject.h"

static bool hook_running;

/* What one replaced call needs to run its hook after the real call. */
struct call {
    const char *function;
    const char *name;
    unsigned long n;
};

/*
 * Starts call C of FUNCTION, counted in *COUNT: runs the hook before it, and
 * returns true, with *ERROR set, when FUNCTION-errno says it is to fail.
 */
static bool begin(struct call *c, const char *function, const char *name, unsigned long *count,
                  int *error) {
    c->function = function;
    c->name = name;
    c->n = ++*count;
    run_hook("before", function, c->n, name, &hook_running);
    char file[64];
    snprintf(file, sizeof file, "%s-errno", function);
    long long value;
    if (state_number(file, &value)) {
        *error = (int)value;
        return true;
    }
    return false;
}

/* Ends call C, whose result is RESULT: runs the hook after it, leaving errno as the call set it. */
static int end(const struct call *c, int result) {
    int saved = errno;
    run_hook("after", c->function, c->n, c->name, &hook_running);
    errno = saved;
    return result;
}

/* Whether a call is to go straight through: a hook is running, or no test is listening. */
static bool passing(void) {
    return hook_running || !inject_started || getenv("INJECT_STATE") == NULL;
}

static const char *fd_name(int fd, char buf[MAXPATHLEN]) {
    int saved = errno;
    bool named = fcntl(fd, F_GETPATH, buf) == 0;
    errno = saved;
    return named ? buf : "-";
}

#define FAIL_OR(call_, error_, real_) ((call_) ? (errno = (error_), -1) : (real_))

static unsigned long lstat_calls;
static int lstat_as_set(const char *path, struct stat *st) {
    if (passing()) {
        return lstat(path, st);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "lstat", path, &lstat_calls, &error), error, lstat(path, st));
    if (result == 0 && state_has_line("dataless", path)) {
        st->st_flags |= SF_DATALESS;
    }
    if (result == 0 && state_has_line("compressed", path)) {
        st->st_flags |= UF_COMPRESSED;
    }
    if (result == 0 && state_has_line("plain", path)) {
        st->st_flags &= ~(uint32_t)UF_COMPRESSED;
    }
    return end(&c, result);
}

static unsigned long fstat_calls;
static int fstat_as_set(int fd, struct stat *st) {
    if (passing()) {
        return fstat(fd, st);
    }
    char buf[MAXPATHLEN];
    const char *name = fd_name(fd, buf);
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fstat", name, &fstat_calls, &error), error, fstat(fd, st));
    if (result == 0 && state_has_line("theirs", name)) {
        st->st_uid += 1;
    }
    if (result == 0 && state_has_line("dataless", name)) {
        st->st_flags |= SF_DATALESS;
    }
    return end(&c, result);
}

static unsigned long fstatat_calls;
static int fstatat_as_set(int dirfd, const char *name, struct stat *st, int flags) {
    if (passing()) {
        return fstatat(dirfd, name, st, flags);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fstatat", name, &fstatat_calls, &error), error,
                         fstatat(dirfd, name, st, flags));
    return end(&c, result);
}

static unsigned long open_calls;
static int open_as_set(const char *path, int flags, ...) {
    va_list args;
    va_start(args, flags);
    int mode = (flags & O_CREAT) != 0 ? va_arg(args, int) : 0;
    va_end(args);
    if (passing()) {
        return open(path, flags, mode);
    }
    struct call c;
    int error;
    int result =
        FAIL_OR(begin(&c, "open", path, &open_calls, &error), error, open(path, flags, mode));
    return end(&c, result);
}

static unsigned long openat_calls;
static int openat_as_set(int dirfd, const char *name, int flags, ...) {
    va_list args;
    va_start(args, flags);
    int mode = (flags & O_CREAT) != 0 ? va_arg(args, int) : 0;
    va_end(args);
    if (passing()) {
        return openat(dirfd, name, flags, mode);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "openat", name, &openat_calls, &error), error,
                         openat(dirfd, name, flags, mode));
    return end(&c, result);
}

static unsigned long read_calls;
static ssize_t read_as_set(int fd, void *buf, size_t size) {
    if (passing()) {
        return read(fd, buf, size);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    if (begin(&c, "read", fd_name(fd, name), &read_calls, &error)) {
        errno = error;
        int result = -1;
        return end(&c, result);
    }
    ssize_t got = read(fd, buf, size);
    int saved = errno;
    run_hook("after", c.function, c.n, c.name, &hook_running);
    errno = saved;
    return got;
}

static unsigned long unlinkat_calls;
static int unlinkat_as_set(int dirfd, const char *name, int flags) {
    if (passing()) {
        return unlinkat(dirfd, name, flags);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "unlinkat", name, &unlinkat_calls, &error), error,
                         unlinkat(dirfd, name, flags));
    return end(&c, result);
}

static unsigned long flock_calls;
static int flock_as_set(int fd, int operation) {
    if (passing()) {
        return flock(fd, operation);
    }
    char buf[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "flock", fd_name(fd, buf), &flock_calls, &error), error,
                         flock(fd, operation));
    return end(&c, result);
}

static unsigned long readdir_calls;
static struct dirent *readdir_as_set(DIR *dir) {
    if (passing()) {
        return readdir(dir);
    }
    struct call c;
    int error;
    struct dirent *entry = NULL;
    if (begin(&c, "readdir", "-", &readdir_calls, &error)) {
        errno = error;
    } else {
        entry = readdir(dir);
    }
    int saved = errno;
    run_hook("after", c.function, c.n, c.name, &hook_running);
    errno = saved;
    return entry;
}

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    return -1;
}

/* Fills BUF, SIZE bytes, from the hex digits in getattrlist-reply; false if it is absent. */
static bool reply_as_set(void *buf, size_t size) {
    char hex[16384];
    if (!read_state("getattrlist-reply", hex, sizeof hex)) {
        return false;
    }
    unsigned char *out = buf;
    size_t n = 0;
    for (const char *p = hex; p[0] != '\0' && p[1] != '\0' && n < size;) {
        int hi = hex_digit(p[0]), lo = hex_digit(p[1]);
        if (hi < 0 || lo < 0) {
            p++;
            continue;
        }
        out[n++] = (unsigned char)(hi * 16 + lo);
        p += 2;
    }
    memset(out + n, 0, size - n);
    return true;
}

static unsigned long fgetattrlist_calls;
static int fgetattrlist_as_set(int fd, void *list, void *buf, size_t size, unsigned int options) {
    if (passing()) {
        return fgetattrlist(fd, list, buf, size, options);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result;
    if (begin(&c, "fgetattrlist", fd_name(fd, name), &fgetattrlist_calls, &error)) {
        errno = error;
        result = -1;
    } else if (reply_as_set(buf, size)) {
        result = 0;
    } else {
        result = fgetattrlist(fd, list, buf, size, options);
    }
    return end(&c, result);
}

static unsigned long fsetattrlist_calls;
static int fsetattrlist_as_set(int fd, void *list, void *buf, size_t size, unsigned int options) {
    const struct attrlist *a = list;
    if (passing() || a->commonattr != ATTR_CMN_CRTIME || a->fileattr != 0 || a->dirattr != 0 ||
        a->volattr != 0 || a->forkattr != 0) {
        return fsetattrlist(fd, list, buf, size, options);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fsetattrlist", fd_name(fd, name), &fsetattrlist_calls, &error),
                         error, fsetattrlist(fd, list, buf, size, options));
    return end(&c, result);
}

static unsigned long fcopyfile_calls;
static int fcopyfile_as_set(int from, int to, copyfile_state_t state, copyfile_flags_t flags) {
    if (passing()) {
        return fcopyfile(from, to, state, flags);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fcopyfile", fd_name(to, name), &fcopyfile_calls, &error), error,
                         fcopyfile(from, to, state, flags));
    return end(&c, result);
}

static unsigned long fchown_calls;
static int fchown_as_set(int fd, uid_t owner, gid_t group) {
    if (passing()) {
        return fchown(fd, owner, group);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fchown", fd_name(fd, name), &fchown_calls, &error), error,
                         fchown(fd, owner, group));
    return end(&c, result);
}

static unsigned long fchmodx_np_calls;
static int fchmodx_np_as_set(int fd, filesec_t sec) {
    if (passing()) {
        return fchmodx_np(fd, sec);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fchmodx_np", fd_name(fd, name), &fchmodx_np_calls, &error),
                         error, fchmodx_np(fd, sec));
    return end(&c, result);
}

static unsigned long fchmod_calls;
static int fchmod_as_set(int fd, mode_t mode) {
    if (passing()) {
        return fchmod(fd, mode);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fchmod", fd_name(fd, name), &fchmod_calls, &error), error,
                         fchmod(fd, mode));
    return end(&c, result);
}

static unsigned long fclonefileat_calls;
static int fclonefileat_as_set(int src_fd, int dst_dirfd, const char *dst, uint32_t flags) {
    if (passing()) {
        return fclonefileat(src_fd, dst_dirfd, dst, flags);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fclonefileat", dst, &fclonefileat_calls, &error), error,
                         fclonefileat(src_fd, dst_dirfd, dst, flags));
    return end(&c, result);
}

static unsigned long renameatx_np_calls;
static int renameatx_np_as_set(int from_dirfd, const char *from, int to_dirfd, const char *to,
                               unsigned int flags) {
    if (passing()) {
        return renameatx_np(from_dirfd, from, to_dirfd, to, flags);
    }
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "renameatx_np", from, &renameatx_np_calls, &error), error,
                         renameatx_np(from_dirfd, from, to_dirfd, to, flags));
    return end(&c, result);
}

static unsigned long acl_get_fd_np_calls;
static acl_t acl_get_fd_np_as_set(int fd, acl_type_t type) {
    if (passing()) {
        return acl_get_fd_np(fd, type);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    acl_t acl = NULL;
    if (begin(&c, "acl_get_fd_np", fd_name(fd, name), &acl_get_fd_np_calls, &error)) {
        errno = error;
    } else {
        acl = acl_get_fd_np(fd, type);
    }
    int saved = errno;
    run_hook("after", c.function, c.n, c.name, &hook_running);
    errno = saved;
    return acl;
}

static unsigned long acl_set_fd_np_calls;
static int acl_set_fd_np_as_set(int fd, acl_t acl, acl_type_t type) {
    if (passing()) {
        return acl_set_fd_np(fd, acl, type);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result =
        FAIL_OR(begin(&c, "acl_set_fd_np", fd_name(fd, name), &acl_set_fd_np_calls, &error), error,
                acl_set_fd_np(fd, acl, type));
    return end(&c, result);
}

static unsigned long fsetxattr_calls;
static int fsetxattr_as_set(int fd, const char *attr, const void *value, size_t size,
                            uint32_t position, int options) {
    if (passing() || strcmp(attr, "com.apple.quarantine") != 0) {
        return fsetxattr(fd, attr, value, size, position, options);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    int result = FAIL_OR(begin(&c, "fsetxattr", fd_name(fd, name), &fsetxattr_calls, &error), error,
                         fsetxattr(fd, attr, value, size, position, options));
    return end(&c, result);
}

static unsigned long fgetxattr_calls;
static ssize_t fgetxattr_as_set(int fd, const char *attr, void *value, size_t size,
                                uint32_t position, int options) {
    if (passing() || value != NULL || size != 0 || strcmp(attr, "com.apple.quarantine") != 0) {
        return fgetxattr(fd, attr, value, size, position, options);
    }
    char name[MAXPATHLEN];
    struct call c;
    int error;
    if (begin(&c, "fgetxattr", fd_name(fd, name), &fgetxattr_calls, &error)) {
        errno = error;
        int result = -1;
        return end(&c, result);
    }
    ssize_t got = fgetxattr(fd, attr, value, size, position, options);
    int saved = errno;
    run_hook("after", c.function, c.n, c.name, &hook_running);
    errno = saved;
    return got;
}

static int pthread_create_refused(pthread_t *thread, const pthread_attr_t *attr,
                                  void *(*start)(void *), void *arg) {
    if (passing()) {
        return pthread_create(thread, attr, start, arg);
    }
    return EAGAIN;
}

#define INTERPOSE(replacement, replacee)                                                           \
    __attribute__((used, section("__DATA,__interpose"))) static const struct {                     \
        const void *with;                                                                          \
        const void *of;                                                                            \
    } interpose_##replacee = {(const void *)(replacement), (const void *)(replacee)}

INTERPOSE(lstat_as_set, lstat);
INTERPOSE(fstat_as_set, fstat);
INTERPOSE(fstatat_as_set, fstatat);
INTERPOSE(open_as_set, open);
INTERPOSE(openat_as_set, openat);
INTERPOSE(read_as_set, read);
INTERPOSE(unlinkat_as_set, unlinkat);
INTERPOSE(flock_as_set, flock);
INTERPOSE(readdir_as_set, readdir);
INTERPOSE(fgetattrlist_as_set, fgetattrlist);
INTERPOSE(fsetattrlist_as_set, fsetattrlist);
INTERPOSE(fcopyfile_as_set, fcopyfile);
INTERPOSE(fchown_as_set, fchown);
INTERPOSE(fchmodx_np_as_set, fchmodx_np);
INTERPOSE(fchmod_as_set, fchmod);
INTERPOSE(fclonefileat_as_set, fclonefileat);
INTERPOSE(renameatx_np_as_set, renameatx_np);
INTERPOSE(acl_get_fd_np_as_set, acl_get_fd_np);
INTERPOSE(acl_set_fd_np_as_set, acl_set_fd_np);
INTERPOSE(fsetxattr_as_set, fsetxattr);
INTERPOSE(fgetxattr_as_set, fgetxattr);
INTERPOSE(pthread_create_refused, pthread_create);
