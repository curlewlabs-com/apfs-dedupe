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
past NOTE_KIB, leaves a note in the --note file saying where
the cache is and how to clear it. It deletes nothing: the cache is shared with
anyone who runs fclones --cache by hand, and clearing it is theirs to decide.

Usage: cache_lock.py --why FILE [--note FILE] -- fclones ARG...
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
# and snap.<hex>. Only these are counted, so nothing else that happens to sit in
# the directory is taken for the cache.
CACHE_FILES = ("conf", "db")
# sled names a snapshot snap.<16 uppercase hex digits>, with .generating while it
# is being written.
SNAPSHOT = re.compile(r"snap\.[0-9A-F]{16}(\.generating)?")
# fclones never prunes its cache; past this a run says where it is and how to
# clear it. About four times what a cold run over 4.35M entries left (1.1 GB).
NOTE_KIB = 4 * 1024 * 1024


def cache_kib(path: str) -> int:
    """The allocated size of fclones' own cache files in path. Nothing is read
    but their metadata, and nothing is followed."""
    total = 0
    with os.scandir(path) as entries:
        for entry in entries:
            if entry.name in CACHE_FILES or SNAPSHOT.fullmatch(entry.name):
                st = entry.stat(follow_symlinks=False)
                if stat.S_ISREG(st.st_mode):
                    total += st.st_blocks // 2
    return total


def check_size(path: str, note: str) -> None:
    """Leave a note for the wrapper to print when the cache is past NOTE_KIB.
    fclones never prunes its cache, and clearing it is the user's call, so this
    says where it is and how to clear it, and deletes nothing."""
    try:
        size = cache_kib(path)
    except OSError as e:
        text = f"note: cannot measure the hash cache ({path}: {e.strerror})."
    else:
        if size <= NOTE_KIB:
            return
        text = (
            f"note: the hash cache ({path}) holds {size / (1024 * 1024):.1f} GiB, past "
            "4 GiB; fclones never prunes it. To clear it, pause any scheduled run and "
            "let running ones (apfs-dedupe, or fclones --cache of your own) finish; "
            "check nothing anywhere under it is an .apfsdedupe-work directory (that "
            "would hold originals left by an interrupted --apply) or anything else "
            "of yours; then remove the directory. The next run hashes from scratch."
        )
    try:
        with open(note, "w", encoding="utf-8", errors="backslashreplace") as f:
            f.write(text + "\n")
    except OSError as e:
        # The note is best effort, but its loss is said, on the stderr the
        # wrapper replays as fclones' own. The errno's name, not its message, so
        # the wrapper's count of unreadable folders does not take it for one;
        # and a failure to say so (a full disk) does not stop the run either.
        name = errno.errorcode.get(e.errno or 0, "unknown error")
        try:
            print(
                f"cache_lock: cannot write the cache size note ({name})",
                file=sys.stderr,
            )
        except OSError:
            pass


def main(argv: Sequence[str]) -> int:
    args = list(argv)
    note = ""
    if len(args) >= 4 and args[2] == "--note":
        note = args[3]
        del args[2:4]
    if len(args) < 4 or args[0] != "--why" or args[2] != "--":
        print(
            "usage: cache_lock.py --why FILE [--note FILE] -- COMMAND ARG...",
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
    if note:
        check_size(path, note)
    os.set_inheritable(fd, True)
    try:
        os.execvp(command[0], command)
    except OSError as e:
        print(f"cache_lock: cannot run {command[0]}: {e.strerror}", file=sys.stderr)
        return 127


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
