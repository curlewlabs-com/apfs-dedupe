/*
 * with-cache-lock and clear-cache: fclones' hash cache, held against a second
 * run, and cleared when it grows too large or the scheduled job is removed.
 *
 *   apfs-dedupe-engine with-cache-lock --why FILE [--note FILE] -- fclones ARG...
 *
 * fclones locks the database in its cache when it opens it, so of two runs at
 * once the second would fail outright. apfs-dedupe.sh starts the cached
 * fclones through this command, which takes an exclusive flock(2) on the
 * cache directory and then becomes fclones by exec. The lock is on a
 * descriptor fclones itself holds, so it lasts exactly as long as the process
 * with the database open, whatever happens to the wrapper, and fclones' exit
 * status is the caller's. Locking the directory rather than a file beside it
 * leaves nothing new in the tree for a scan to find.
 *
 * When another run holds the lock this exits 75 (EX_TEMPFAIL) without running
 * fclones, and the wrapper ends the run. When the lock cannot be taken at all
 * it exits 73 (EX_CANTCREAT), with the reason in the --why file when that can
 * be written, rather than on stderr, which the wrapper reads as fclones' own.
 * fclones never exits with either code.
 *
 * The directory is found the way fclones finds it: $HOME when it is set and
 * not empty (relative or not), otherwise the account's home, then
 * Library/Caches/fclones.
 *
 * The lock follows the directory it opened. Deleting or replacing the
 * directory while a run uses it would let the next run lock a new one while
 * the old database is still open, which is why clearing unlinks files inside
 * it and never removes the directory.
 *
 * fclones never prunes its cache. With --note, once the lock is held and
 * before fclones starts, this adds up the allocated size of fclones' own cache
 * files and, past LIMIT_KIB, removes them and leaves a note in the --note file
 * saying so. The cache is shared with anyone who runs fclones --cache by hand,
 * so their next run is cold too; what is lost is hashing time, never a file.
 *
 *   apfs-dedupe-engine clear-cache
 *
 * For install-daily.sh --uninstall: takes the same lock on the same directory,
 * removes the same files, and says on stdout what became of the cache. The
 * directory itself, and the empty blobs directory fclones keeps in it, are
 * left: only files it can name are removed, never a directory.
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sysexits.h>
#include <unistd.h>

#include "commands.h"
#include "errno_name.h"
#include "memory.h"
#include "quote.h"

/*
 * fclones never prunes its cache; past this a run clears it. About four times
 * what a cold run over 4.35M entries left (1.1 GB), so a tree that size is
 * cleared only once dead entries outnumber live ones several times over.
 */
#define LIMIT_KIB (4LL * 1024 * 1024)

/*
 * Why the cache was left when a run, this tool's or fclones --cache by hand,
 * has it open: the one reason an uninstall run again later can get past.
 */
static const char IN_USE[] = "a run is using it";
static const char NOT_PLAIN_DB[] = "db is not a plain file";

static const char USAGE[] =
    "usage: apfs-dedupe-engine with-cache-lock --why FILE [--note FILE] -- COMMAND ARG...\n"
    "       apfs-dedupe-engine clear-cache\n";

/*
 * Why clearing stopped, or why the cache could not be measured. It holds raw
 * name bytes; print_path escapes them where the message goes. A name read
 * from a directory is shorter than PATH_MAX, the size of struct dirent's
 * d_name, so nothing written here is cut.
 */
struct why {
    char text[PATH_MAX + 64];
};

/*
 * The cache directory, as fclones finds it, in memory the caller frees; or
 * NULL when there is no HOME and no home directory for this uid.
 */
static char *cache_dir(void) {
    const char *home = getenv("HOME");
    if (home == NULL || home[0] == '\0') {
        struct passwd *pw = getpwuid(getuid());
        if (pw == NULL) {
            return NULL;
        }
        home = pw->pw_dir;
    }
    size_t len = strlen(home);
    const char *sep = len > 0 && home[len - 1] != '/' ? "/" : "";
    static const char tail[] = "Library/Caches/fclones";
    size_t size = len + strlen(sep) + sizeof tail;
    char *path = alloc_array(size, 1);
    snprintf(path, size, "%s%s%s", home, sep, tail);
    return path;
}

/*
 * sled names a snapshot snap.<16 uppercase hex digits>, with .generating while
 * it is being written.
 */
static bool is_snapshot(const char *name) {
    if (strncmp(name, "snap.", 5) != 0) {
        return false;
    }
    const char *p = name + 5;
    for (int i = 0; i < 16; i++) {
        if (!((p[i] >= '0' && p[i] <= '9') || (p[i] >= 'A' && p[i] <= 'F'))) {
            return false;
        }
    }
    return p[16] == '\0' || strcmp(p + 16, ".generating") == 0;
}

/*
 * The files fclones 0.35.0 keeps its hash cache in (a sled database): conf, db
 * and snap.<hex>. Only these are counted or removed, so nothing else that
 * happens to sit in the directory is taken for the cache.
 */
static bool is_cache_file(const char *name) {
    return strcmp(name, "conf") == 0 || strcmp(name, "db") == 0 || is_snapshot(name);
}

/*
 * The errno's name, not its message, after the name of the file it concerns
 * when there is one: the wrapper replays the note, when it has no file for
 * it, as fclones' own stderr, where a message such as "Operation not
 * permitted" would be counted as a folder it could not read.
 */
static void reason(struct why *why, const char *name, int error) {
    if (name != NULL) {
        snprintf(why->text, sizeof why->text, "%s: %s", name, errno_name(error));
    } else {
        snprintf(why->text, sizeof why->text, "%s", errno_name(error));
    }
}

struct names {
    char **v;
    size_t n;
};

static void free_names(struct names *names) {
    for (size_t i = 0; i < names->n; i++) {
        free(names->v[i]);
    }
    free(names->v);
}

/*
 * A copy of the names in the directory open on DIR, other than . and ..; or
 * false with errno set if it cannot be listed. The listing reads a duplicate
 * of DIR, which shares its offset, so it starts and ends at the beginning.
 */
static bool list_dir(int dir, struct names *names) {
    names->v = NULL;
    names->n = 0;
    int fd = dup(dir);
    if (fd < 0) {
        return false;
    }
    DIR *d = fdopendir(fd);
    if (d == NULL) {
        int error = errno;
        close(fd);
        errno = error;
        return false;
    }
    rewinddir(d);
    for (;;) {
        errno = 0;
        struct dirent *e = readdir(d);
        if (e == NULL) {
            break;
        }
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) {
            continue;
        }
        size_t len = strlen(e->d_name);
        char *copy = alloc_array(len + 1, 1);
        memcpy(copy, e->d_name, len + 1);
        names->v = grow_array(names->v, names->n + 1, sizeof *names->v);
        names->v[names->n++] = copy;
    }
    int error = errno;
    rewinddir(d);
    closedir(d);
    if (error != 0) {
        free_names(names);
        errno = error;
        return false;
    }
    return true;
}

static bool listed(const struct names *names, const char *name) {
    for (size_t i = 0; i < names->n; i++) {
        if (strcmp(names->v[i], name) == 0) {
            return true;
        }
    }
    return false;
}

static int compare_names(const void *a, const void *b) {
    return strcmp(*(char *const *)a, *(char *const *)b);
}

/*
 * The allocated size in KiB of fclones' own cache files in the directory open
 * on DIR. Nothing is read but their metadata, and nothing is followed.
 */
static bool cache_kib(int dir, long long *kib, struct why *why) {
    struct names names;
    if (!list_dir(dir, &names)) {
        reason(why, NULL, errno);
        return false;
    }
    long long total = 0;
    for (size_t i = 0; i < names.n; i++) {
        if (!is_cache_file(names.v[i])) {
            continue;
        }
        struct stat st;
        if (fstatat(dir, names.v[i], &st, AT_SYMLINK_NOFOLLOW) != 0) {
            reason(why, names.v[i], errno);
            free_names(&names);
            return false;
        }
        if (S_ISREG(st.st_mode)) {
            total += st.st_blocks / 2;
        }
    }
    free_names(&names);
    *kib = total;
    return true;
}

/* The errors that mean a lock is held by someone else. */
static bool held_elsewhere(int error) {
    return error == EWOULDBLOCK || error == EALREADY || error == EINPROGRESS;
}

/*
 * Why the clear stopped on ERROR, from a call on NAME when there is one. A
 * lock held elsewhere is the one on db, which fclones holds while it has the
 * cache open.
 */
static void failed(struct why *why, const char *name, int error) {
    if (held_elsewhere(error)) {
        snprintf(why->text, sizeof why->text, "%s", IN_USE);
    } else {
        reason(why, name, error);
    }
}

/*
 * Why NAME stops the clear, or false when it may go ahead: NAME must be
 * absent, or listed under exactly that name as a plain file. On a volume that
 * ignores case, a lookup of NAME can reach an entry listed otherwise (DB,
 * CONF), which fclones reads as its own but the clear would not remove.
 */
static bool unremovable(int dir, const struct names *names, const char *name, struct why *why) {
    struct stat st;
    if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
        if (errno == ENOENT) {
            return false;
        }
        failed(why, name, errno);
        return true;
    }
    if (!listed(names, name)) {
        snprintf(why->text, sizeof why->text, "%s is not listed under that exact name", name);
        return true;
    }
    if (!S_ISREG(st.st_mode)) {
        snprintf(why->text, sizeof why->text, "%s is not a plain file", name);
        return true;
    }
    return false;
}

/*
 * The part of empty_cache after db is open (DB, or -1 when there was none).
 * Sets *DB_REMOVED when db was unlinked.
 */
static bool remove_cache_files(int dir, int db, bool *db_removed, struct why *why) {
    struct stat held = {0};
    if (db >= 0) {
        if (fstat(db, &held) != 0) {
            failed(why, NULL, errno);
            return false;
        }
        if (!S_ISREG(held.st_mode)) {
            snprintf(why->text, sizeof why->text, "%s", NOT_PLAIN_DB);
            return false;
        }
        if (flock(db, LOCK_EX | LOCK_NB) != 0) {
            failed(why, NULL, errno);
            return false;
        }
    }
    struct names names;
    if (!list_dir(dir, &names)) {
        failed(why, NULL, errno);
        return false;
    }

    /* Snapshots in name order, then db, then conf. */
    char **order = alloc_array(names.n + 2, sizeof *order);
    size_t count = 0;
    for (size_t i = 0; i < names.n; i++) {
        if (strncmp(names.v[i], "snap.", 5) == 0) {
            order[count++] = names.v[i];
        }
    }
    qsort(order, count, sizeof *order, compare_names);
    bool ok = false;
    for (size_t i = 0; i < count; i++) {
        if (!is_snapshot(order[i])) {
            snprintf(why->text, sizeof why->text, "%s is not one of fclones' own snapshot files",
                     order[i]);
            goto done;
        }
    }
    order[count++] = "db";
    order[count++] = "conf";
    for (size_t i = 0; i < count; i++) {
        if (unremovable(dir, &names, order[i], why)) {
            goto done;
        }
    }
    if (listed(&names, "db")) {
        struct stat st;
        if (fstatat(dir, "db", &st, AT_SYMLINK_NOFOLLOW) != 0) {
            failed(why, "db", errno);
            goto done;
        }
        if (db < 0 || st.st_dev != held.st_dev || st.st_ino != held.st_ino) {
            snprintf(why->text, sizeof why->text, "%s", IN_USE);
            goto done;
        }
    }
    for (size_t i = 0; i < count; i++) {
        if (!listed(&names, order[i])) {
            continue;
        }
        if (unlinkat(dir, order[i], 0) != 0) {
            failed(why, order[i], errno);
            goto done;
        }
        if (strcmp(order[i], "db") == 0) {
            *db_removed = true;
        }
    }
    ok = true;
done:
    free(order);
    free_names(&names);
    return ok;
}

/*
 * Remove fclones' own cache files from the locked directory open on DIR, and
 * return true when they are gone, else false with why it stopped.
 *
 * Snapshots first, then db, then conf: with fclones 0.35.0 the cache still
 * opens after each step, while a snapshot left without its db makes fclones
 * exit 1. So the first file that cannot be removed stops the rest, and before
 * the first removal so does anything fclones would read as one of its files
 * that this will not remove: a snap. name not in sled's own form, or any of
 * the names it acts on that unremovable() refuses. Each file is removed by the
 * name the listing gave, relative to DIR; nothing is followed or removed
 * recursively, and nothing else is touched.
 *
 * fclones holds a flock on db for as long as it has the cache open, and a run
 * of fclones --cache by hand takes only that, not the lock on the directory.
 * So it is taken first, before the listing, and held for the rest of this
 * process, across the exec into fclones: an fclones that opened the old db
 * before it was removed then cannot lock it and write a snapshot for a
 * database that is gone. When db is still there it is let go, since fclones
 * locks the same file. A db that is not the one locked (none was there when
 * the lock was tried) means an fclones has just started, and stops the rest.
 * O_NONBLOCK, so a FIFO named db cannot hang the open.
 *
 * Unlike every other descriptor here, db is opened without O_CLOEXEC, so that
 * it is the one fclones inherits with nothing to change between: a db that
 * stays is closed below, and clear-cache never execs.
 */
static bool empty_cache(int dir, struct why *why) {
    int db = openat(dir, "db", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (db < 0 && errno != ENOENT) {
        if (errno == ELOOP) {
            snprintf(why->text, sizeof why->text, "%s", NOT_PLAIN_DB);
        } else {
            reason(why, "db", errno);
        }
        return false;
    }
    bool db_removed = false;
    bool ok = remove_cache_files(dir, db, &db_removed, why);
    if (db >= 0 && !db_removed) {
        close(db);
    }
    return ok;
}

/*
 * Write why the lock could not be taken to the file WHY, if it can be
 * written, and give the status that sends the run uncached either way.
 */
static int cannot_lock(const char *why, const char *path, const char *text) {
    FILE *f = fopen(why, "w");
    if (f != NULL) {
        if (path != NULL) {
            print_path(f, path, strlen(path));
            fputs(": ", f);
        }
        print_path(f, text, strlen(text));
        putc('\n', f);
        fclose(f);
    }
    return EX_CANTCREAT;
}

/* What check_size has to say. */
static void print_note(FILE *out, const char *path, bool measured, double gib, bool cleared,
                       const struct why *why) {
    fputs("note: ", out);
    if (!measured) {
        fputs("cannot measure the hash cache (", out);
        print_path(out, path, strlen(path));
        fputs(": ", out);
        print_path(out, why->text, strlen(why->text));
        fputs(").\n", out);
        return;
    }
    fputs("the hash cache (", out);
    print_path(out, path, strlen(path));
    if (cleared) {
        fprintf(out,
                ") held %.1f GiB, past 4 GiB, so it was cleared; this run hashes from scratch.\n",
                gib);
    } else {
        fprintf(out, ") holds %.1f GiB, past 4 GiB, and could not be cleared (", gib);
        print_path(out, why->text, strlen(why->text));
        fputs("); this run uses it as it is.\n", out);
    }
}

/*
 * Clear the cache when it is past LIMIT_KIB, and leave a note saying so for
 * the wrapper to print. With no note file, or one that cannot be written, the
 * note goes to stderr, which the wrapper replays as fclones' own, so what
 * became of the cache is said either way. A failure to say so (a full disk)
 * does not stop the run.
 */
static void check_size(int dir, const char *path, const char *note) {
    struct why why = {{0}};
    long long kib = 0;
    bool measured = cache_kib(dir, &kib, &why);
    if (measured && kib <= LIMIT_KIB) {
        return;
    }
    /* The size is printed only here, so it is formatted here too. */
    double gib = (double)kib / (1024 * 1024);
    bool cleared = measured && empty_cache(dir, &why);
    if (note[0] != '\0') {
        FILE *f = fopen(note, "w");
        if (f != NULL) {
            print_note(f, path, measured, gib, cleared, &why);
            if (fclose(f) == 0) {
                return;
            }
        }
    }
    print_note(stderr, path, measured, gib, cleared, &why);
}

/*
 * Create PATH and each missing directory above it, with the result
 * os.makedirs(path, exist_ok=True) had, so that the --why reason names the
 * same error: a directory above that exists, as anything, is passed over and
 * the next mkdir reports what is wrong with it, and PATH may already exist as
 * a directory, which stat decides rather than mkdir's errno. -1 with errno
 * set on failure.
 *
 * One mkdir per component, in a loop over PATH's own bytes, each separator
 * cut to a NUL in turn and put back: HOME comes from the environment and can
 * have any number of components, so the walk neither recurses nor allocates.
 * PATH never ends in a slash, since it ends in fclones; repeated slashes are
 * one separator.
 */
static int make_dirs(char *path) {
    for (size_t i = 1;; i++) {
        bool last = path[i] == '\0';
        if (!last && (path[i] != '/' || path[i - 1] == '/')) {
            continue;
        }
        char saved = path[i];
        path[i] = '\0';
        int error = mkdir(path, 0777) == 0 ? 0 : errno;
        struct stat st;
        bool exists = error != 0 && stat(path, &st) == 0;
        path[i] = saved;
        if (error != 0 &&
            (last ? !(exists && S_ISDIR(st.st_mode)) : !(exists || error == EEXIST))) {
            errno = error;
            return -1;
        }
        if (last) {
            return 0;
        }
    }
}

int with_cache_lock(int argc, char **argv) {
    if (argc < 2 || strcmp(argv[0], "--why") != 0) {
        fputs(USAGE, stderr);
        return EX_USAGE;
    }
    const char *why = argv[1];
    const char *note = NULL;
    int i = 2;
    if (argc - i >= 2 && strcmp(argv[i], "--note") == 0) {
        note = argv[i + 1];
        i += 2;
    }
    if (argc - i < 2 || strcmp(argv[i], "--") != 0) {
        fputs(USAGE, stderr);
        return EX_USAGE;
    }
    char **command = argv + i + 1;

    char *path = cache_dir();
    if (path == NULL) {
        char text[64];
        snprintf(text, sizeof text, "no home directory for uid %u", getuid());
        return cannot_lock(why, NULL, text);
    }
    if (make_dirs(path) != 0) {
        return cannot_lock(why, path, strerror(errno));
    }
    /*
     * Without O_CLOEXEC, unlike the engine's other descriptors: fclones is to
     * inherit this one, and with it the lock. Every path that does not exec
     * ends the process, and nothing forks.
     */
    int dir = open(path, O_RDONLY | O_DIRECTORY);
    if (dir < 0) {
        return cannot_lock(why, path, strerror(errno));
    }
    if (flock(dir, LOCK_EX | LOCK_NB) != 0) {
        if (held_elsewhere(errno)) {
            return EX_TEMPFAIL;
        }
        return cannot_lock(why, path, strerror(errno));
    }
    if (note != NULL) {
        check_size(dir, path, note);
    }
    /* fclones holds the lock from here on. */
    execvp(command[0], command);
    int error = errno;
    fputs("apfs-dedupe-engine: cannot run ", stderr);
    print_path(stderr, command[0], strlen(command[0]));
    fprintf(stderr, ": %s\n", strerror(error));
    return 127;
}

int clear_cache(int argc, char **argv) {
    (void)argv;
    if (argc != 0) {
        fputs(USAGE, stderr);
        return EX_USAGE;
    }
    char *path = cache_dir();
    if (path == NULL) {
        printf("fclones' hash cache was left in place (no home directory for uid %u).\n", getuid());
        return 1;
    }
    int dir = open(path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC);
    if (dir < 0) {
        if (errno == ENOENT) {
            return 0;
        }
        int error = errno;
        fputs("The fclones hash cache at ", stdout);
        print_path(stdout, path, strlen(path));
        printf(" was left in place (%s).\n", strerror(error));
        return 1;
    }
    struct why why = {{0}};
    bool cleared = false;
    if (flock(dir, LOCK_EX | LOCK_NB) != 0) {
        snprintf(why.text, sizeof why.text, "%s", held_elsewhere(errno) ? IN_USE : strerror(errno));
    } else {
        cleared = empty_cache(dir, &why);
    }
    close(dir);
    if (!cleared) {
        const char *again = strcmp(why.text, IN_USE) == 0
                                ? "; run the uninstall again once it has finished to remove it"
                                : "";
        fputs("The fclones hash cache at ", stdout);
        print_path(stdout, path, strlen(path));
        fputs(" was left in place (", stdout);
        print_path(stdout, why.text, strlen(why.text));
        printf(")%s.\n", again);
        return 1;
    }
    fputs("Removed the fclones hash cache files at ", stdout);
    print_path(stdout, path, strlen(path));
    fputs(".\n", stdout);
    return 0;
}
