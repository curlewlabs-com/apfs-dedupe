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

Usage: cache_lock.py --why FILE -- fclones ARG...
"""

import fcntl
import os
import pwd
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


def main(argv: Sequence[str]) -> int:
    if len(argv) < 4 or argv[0] != "--why" or argv[2] != "--":
        print("usage: cache_lock.py --why FILE -- COMMAND ARG...", file=sys.stderr)
        return 64
    why, command = argv[1], list(argv[3:])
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
    os.set_inheritable(fd, True)
    try:
        os.execvp(command[0], command)
    except OSError as e:
        print(f"cache_lock: cannot run {command[0]}: {e.strerror}", file=sys.stderr)
        return 127


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
