#!/usr/bin/env python3
"""apfs-dedupe cache lock: run fclones holding the lock on its hash cache.

fclones keeps its hash cache in a database it locks when it opens it, so of two
runs at once the second used to fail outright. apfs-dedupe.sh starts the cached
fclones through this file, which takes an exclusive flock(2) on the cache
directory and then becomes fclones by exec. The lock is on a descriptor fclones
itself holds, so it lasts exactly as long as the process with the database open,
whatever happens to the wrapper, and fclones' exit status is the caller's.

The directory is found the way fclones finds it: $HOME when it is set and not
empty (relative or not), otherwise the account's home, then Library/Caches/
fclones. Locking the directory rather than a file beside it leaves nothing new
in the tree for a scan to find.

When the lock is held by another run this exits EX_TEMPFAIL (75) without running
fclones, and the wrapper ends the run; when it cannot be taken at all, EX_CANTCREAT (73), with the reason
written, when it can be, to the --why file rather than stderr, which the wrapper
reads as fclones' own. fclones never exits with either code.

The lock follows the directory it opened. Deleting or replacing the cache
directory while a run is using it lets the next run lock the new directory while
the old database is still open, so the cache is deleted by hand only when no run
is using it.

fclones never prunes its cache. With --note, once the lock is held and before
fclones starts, this adds up the allocated size of fclones' own cache files and,
past LIMIT_KIB, removes them (clear_cache) and leaves a note in the --note file
saying so. The cache is shared with anyone who runs fclones --cache by hand, so
their next run is cold too; what is lost is hashing time, never a file.

With --clear, for install-daily.sh --uninstall, it takes the same lock on the
same directory and removes the same files. The directory itself, and the empty
blobs directory fclones keeps in it, are left: the tool removes only files it
can name, never a directory.

Usage: cache_lock.py --why FILE [--note FILE] -- fclones ARG...
       cache_lock.py --clear
"""

import errno
import fcntl
import os
import pwd
import re
import stat
import sys
from collections.abc import Sequence

EX_CANTCREAT = 73
EX_TEMPFAIL = 75


def cache_dir() -> str:
    home = os.environ.get("HOME") or pwd.getpwuid(os.getuid()).pw_dir
    return os.path.join(home, "Library", "Caches", "fclones")


def cannot_lock(why: str, reason: str) -> int:
    """Record why the lock could not be taken, if the record can be written, and
    give the code that sends the run uncached either way."""
    try:
        # backslashreplace: a HOME holding bytes that are not UTF-8 must still
        # get its reason written, not an exception that skips the fallback.
        with open(why, "w", encoding="utf-8", errors="backslashreplace") as f:
            f.write(reason + "\n")
    except OSError:
        pass
    return EX_CANTCREAT


# The files fclones 0.35.0 keeps its hash cache in (a sled database): conf, db
# and snap.<hex>. Only these are counted or removed, so nothing else that
# happens to sit in the directory is taken for the cache.
CACHE_FILES = ("conf", "db")
# sled names a snapshot snap.<16 uppercase hex digits>, with .generating while it
# is being written.
SNAPSHOT = re.compile(r"snap\.[0-9A-F]{16}(\.generating)?")
# fclones never prunes its cache; past this a run clears it. About four times
# what a cold run over 4.35M entries left (1.1 GB), so a tree that size is
# cleared only once dead entries outnumber live ones several times over.
LIMIT_KIB = 4 * 1024 * 1024
# Why the cache was left when a run, this tool's or fclones --cache by hand, has
# it open: the one reason an uninstall run again later can get past.
IN_USE = "a run is using it"
NOT_PLAIN_DB = "db is not a plain file"


def cache_kib(fd: int) -> int:
    """The allocated size of fclones' own cache files in the directory open on
    fd. Nothing is read but their metadata, and nothing is followed."""
    total = 0
    with os.scandir(fd) as entries:
        for entry in entries:
            if entry.name in CACHE_FILES or SNAPSHOT.fullmatch(entry.name):
                st = entry.stat(follow_symlinks=False)
                if stat.S_ISREG(st.st_mode):
                    total += st.st_blocks // 2
    return total


def reason(e: OSError) -> str:
    """The errno's name, not its message: the wrapper replays the note, when it
    has no file for it, as fclones' own stderr, where a message such as
    "Operation not permitted" would be counted as a folder it could not read."""
    name = errno.errorcode.get(e.errno or 0, "unknown error")
    return f"{e.filename}: {name}" if isinstance(e.filename, str) else name


def clear_cache(fd: int) -> str:
    """Remove fclones' own cache files from the locked directory open on fd, and
    return "" when they are gone, else why it stopped.

    Snapshots first, then db, then conf: with fclones 0.35.0 the cache still
    opens after each step, while a snapshot left without its db makes fclones
    exit 1. So the first file that cannot be removed stops the rest, and so does
    anything fclones would read as a snapshot or a db that this will not
    remove: a snap. name that is not a plain file in sled's own form, or a db
    that is not a plain file or not listed under that exact name. Each file is removed by the name the listing gave,
    relative to fd, so a lookup that ignores case never reaches another entry;
    nothing is followed or removed recursively, and nothing else is touched.

    fclones holds a flock on db for as long as it has the cache open, and a run
    of fclones --cache by hand takes only that, not this file's lock on the
    directory. So it is taken first, before the listing, and held for the rest
    of this process, across the exec into fclones: an fclones that opened the
    old db before it was removed then cannot lock it and write a snapshot for a
    database that is gone. When db is still there it is let go, since fclones
    locks the same file. A db that is not the one locked (none was there when
    the lock was tried) means an fclones has just started, and stops the rest.
    O_NONBLOCK, so a FIFO named db cannot hang the open."""
    try:
        db = os.open("db", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    except FileNotFoundError:
        db = -1
    except OSError as e:
        return NOT_PLAIN_DB if e.errno == errno.ELOOP else reason(e)
    removed: set[str] = set()
    try:
        if db >= 0:
            if not stat.S_ISREG(os.fstat(db).st_mode):
                return NOT_PLAIN_DB
            fcntl.flock(db, fcntl.LOCK_EX | fcntl.LOCK_NB)
        names = os.listdir(fd)
        snapshots: list[str] = []
        for name in sorted(names):
            if not name.startswith("snap."):
                continue
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if not (SNAPSHOT.fullmatch(name) and stat.S_ISREG(st.st_mode)):
                return f"{name} is not one of fclones' own snapshot files"
            snapshots.append(name)
        if db >= 0 and "db" not in names:
            # On a volume that ignores case, the db opened and locked can be
            # listed as DB: fclones' database, which this would not remove.
            return "the database is not listed as db"
        if "db" in names:
            st = os.stat("db", dir_fd=fd, follow_symlinks=False)
            held = os.fstat(db) if db >= 0 else None
            if held is None or (st.st_dev, st.st_ino) != (held.st_dev, held.st_ino):
                return IN_USE
        for name in [*snapshots, *(n for n in ("db", "conf") if n in names)]:
            if stat.S_ISREG(os.stat(name, dir_fd=fd, follow_symlinks=False).st_mode):
                os.unlink(name, dir_fd=fd)
                removed.add(name)
    except BlockingIOError:
        return IN_USE
    except OSError as e:
        return reason(e)
    finally:
        if db >= 0:
            if "db" in removed:
                os.set_inheritable(db, True)
            else:
                os.close(db)
    return ""


def check_size(fd: int, path: str, note: str) -> None:
    """Clear the cache when it is past LIMIT_KIB, and leave a note saying so for
    the wrapper to print. With no note file, or one that cannot be written, the
    note goes to stderr, which the wrapper replays as fclones' own, so what
    became of the cache is said either way."""
    try:
        size = cache_kib(fd)
    except OSError as e:
        text = f"note: cannot measure the hash cache ({path}: {reason(e)})."
    else:
        if size <= LIMIT_KIB:
            return
        gib = f"{size / (1024 * 1024):.1f} GiB"
        why = clear_cache(fd)
        if why:
            text = (
                f"note: the hash cache ({path}) holds {gib}, past 4 GiB, and could "
                f"not be cleared ({why}); this run uses it as it is."
            )
        else:
            text = (
                f"note: the hash cache ({path}) held {gib}, past 4 GiB, so it was "
                "cleared; this run hashes from scratch."
            )
    if note:
        try:
            with open(note, "w", encoding="utf-8", errors="backslashreplace") as f:
                f.write(text + "\n")
            return
        except OSError:
            pass
    try:
        print(text, file=sys.stderr)
    except OSError:
        # A failure to say so (a full disk) does not stop the run.
        pass


def uninstall(path: str) -> int:
    """--clear: for install-daily.sh --uninstall, say on stdout what became of
    the cache at path. 0 when its files are gone, or it was never there, and 1
    when they were left."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NONBLOCK)
    except FileNotFoundError:
        return 0
    except OSError as e:
        print(f"The fclones hash cache at {path} was left in place ({e.strerror}).")
        return 1
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            why = IN_USE
        except OSError as e:
            why = e.strerror or str(e)
        else:
            why = clear_cache(fd)
        if why:
            again = (
                "; run the uninstall again once it has finished to remove it"
                if why == IN_USE
                else ""
            )
            print(f"The fclones hash cache at {path} was left in place ({why}){again}.")
            return 1
        print(f"Removed the fclones hash cache files at {path}.")
        return 0
    finally:
        os.close(fd)


def main(argv: Sequence[str]) -> int:
    args = list(argv)
    if args == ["--clear"]:
        try:
            path = cache_dir()
        except KeyError:
            print(
                f"fclones' hash cache was left in place (no home directory for uid {os.getuid()})."
            )
            return 1
        return uninstall(path)
    note: str | None = None
    if len(args) >= 4 and args[2] == "--note":
        note = args[3]
        del args[2:4]
    if len(args) < 4 or args[0] != "--why" or args[2] != "--":
        print(
            "usage: cache_lock.py --why FILE [--note FILE] -- COMMAND ARG...\n"
            "       cache_lock.py --clear",
            file=sys.stderr,
        )
        return 64
    why, command = args[1], list(args[3:])
    try:
        path = cache_dir()
    except KeyError:
        return cannot_lock(why, f"no home directory for uid {os.getuid()}")
    try:
        os.makedirs(path, exist_ok=True)
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    except OSError as e:
        return cannot_lock(why, f"{path}: {e.strerror}")
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return EX_TEMPFAIL
    except OSError as e:
        return cannot_lock(why, f"{path}: {e.strerror}")
    if note is not None:
        check_size(fd, path, note)
    os.set_inheritable(fd, True)
    try:
        os.execvp(command[0], command)
    except OSError as e:
        print(f"cache_lock: cannot run {command[0]}: {e.strerror}", file=sys.stderr)
        return 127


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
