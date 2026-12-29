#!/usr/bin/env python3
"""apfs-dedupe apply engine.

Reads an `fclones group --format json` report on stdin and replaces each
duplicate with an APFS clone of the first file in its group, so identical
files share storage (copy-on-write) until one of them is modified.

This exists instead of `fclones dedupe` because several apply details matter
when running broadly, as root, against live data:

  1. Atomic and fd-anchored. We clone canonical into an
     unguessably named temp in a private work directory, then atomically swap it
     with the duplicate, *relative to a fd for the duplicate's parent directory*
     (opened refusing a symlink in any path component). The swap keeps the path
     present and the displaced name available for settlement. Using the dir fds
     (clonefileat/openat/renameatx_np) keeps a local user who owns an ancestor
     from swapping a path component to redirect a root clone elsewhere.
     (fclones moves the original aside first by path, so the path briefly has
     no file -- and stays that way across a crash.)

  2. Copy metadata before the swap. clonefile(2) starts with the canonical's
     metadata. fcopyfile(3) with COPYFILE_METADATA copies the duplicate's
     metadata, including its ACLs, before swapping, and the creation time,
     which that leaves out, is set from the duplicate after it.

  3. Fail-safe. A file we cannot modify -- immutable (uchg), locked by a
     deny ACL, or permission denied -- is skipped with a warning, never
     forced.

  4. Settle after swapping. Checking the displaced inode reduces the race
     after the pre-swap comparison. _Swaps states the rules for when an
     original is deleted, put back or kept, and
     docs/architecture.md#concurrent-writers explains them.

clonefile(2) is not content-verified by the kernel (unlike Linux
FIDEDUPERANGE), so after cloning we re-compare the clone against the
duplicate's current bytes, right before the swap. This guards against the file
changing between fclones' scan and the moment we touch it -- a window of seconds
to minutes on a large run, easily long enough for a build to rewrite an artifact.

macOS / APFS only. See docs/architecture.md for the full rationale.
"""

import argparse
import binascii
import collections
import concurrent.futures
import enum
import errno
import fcntl
import importlib.util
import itertools
import json
import os
import platform
import re
import secrets
import stat
import struct
import sys
import time
from collections.abc import Callable, Iterable, Iterator, Sequence
from typing import NamedTuple, NewType, TypedDict, cast


def _load_sibling(name: str) -> None:
    """Load a private engine dependency without adding its directory to sys.path."""
    path = os.path.join(os.path.dirname(os.path.realpath(__file__)), f"{name}.py")
    previous = sys.modules.get(name)
    if getattr(previous, "__file__", None) == path:
        return
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {name} from {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        if previous is None:
            del sys.modules[name]
        else:
            sys.modules[name] = previous
        raise


# These imports used to be part of this file. Keep them from writing into
# the checkout during direct runs, including as root.
_previous_bytecode_setting = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    # A module launch searches the package root. Isolated and safe-path
    # script launches also omit the engine directory from sys.path.
    if __package__ or sys.flags.safe_path:
        _load_sibling("apfs_syscalls")
        _load_sibling("writer_scan")
    import apfs_syscalls
    import writer_scan
finally:
    sys.dont_write_bytecode = _previous_bytecode_setting

# A path that resolves on its own -- absolute, or relative to the process cwd --
# so it is safe to hand to a path-based syscall and to name a file in a
# diagnostic. The JSON boundary in main() turns scanner strings into FullPath.
FullPath = NewType("FullPath", str)
# A single trailing path component, meaningful ONLY relative to a directory fd.
# Branding it apart from FullPath turns the ambiguous-basename mistake -- logging
# a basename as if it named the file, or opening it by path instead of relative
# to the fd -- into a type error rather than a latent diagnostic regression.
Basename = NewType("Basename", str)


def _display_path(path: FullPath) -> str:
    # A literal backslash must stay distinct from an escaped control character.
    return path if path.isprintable() and "\\" not in path else repr(path)[1:-1]


# Output sinks (see dedupe_group/main): log -> stderr (progress, and per-file skip
# lines only under --verbose -- otherwise skips are summarized by reason, see
# _Skips). emit -> stdout (the report a user redirects to a file): the dry-run
# plan always, and in --apply a per-file `cloned` line only under --verbose
# (otherwise just the run summary).
Log = Callable[[str], None]
Emit = Callable[[str], None]

# fcntl(2) op (from <sys/fcntl.h>): F_LOG2PHYS_EXT maps a file offset+length to
# the physical device offset and contiguous run length of the extent backing it.
# Walking it from byte 0 to EOF yields the file's full extent map; two files on
# the same device with identical maps share all their storage (a prior clone) --
# a physical block belongs to one allocation, so equal device offsets are proof
# of sharing, never coincidence (an offset is meaningful only within its device,
# so _extent_map carries the device id alongside the segments). struct log2phys
# is 4-byte *packed* (legacy 32-bit ABI): flags@0, contigbytes@4, devoffset@12 --
# 20 bytes ("=Iqq"); the naturally aligned "Iqq" is 24 bytes and misreads
# devoffset, returning ERANGE. See _extent_map.
F_LOG2PHYS_EXT = 65
_LOG2PHYS_FMT = "=Iqq"
# F_LOG2PHYS_EXT reports a hole (an unallocated range) with a negative device
# offset; normalize every hole to this sentinel so equal-length holes compare
# equal regardless of the exact negative value returned. A real data extent's
# device offset is a large non-negative number, never this.
_HOLE = -1
# stat(2) st_flags bit (from <sys/stat.h>): the file is a "dataless" placeholder
# -- a cloud-backed file (iCloud Drive, a File Provider) whose contents have been
# evicted to reclaim space. It reports its full logical size but holds no local
# blocks; any read() faults the bytes back down from the cloud. Reading or
# cloning one would re-download deliberately-evicted content, so we never touch
# it: the wrapper excludes the cloud roots from the fclones scan (where the
# download would happen, since fclones hashes by reading), and this is the
# apply-path backstop for a file that reaches the engine unread -- a cached
# fclones run, or direct invocation on hand-built JSON.
SF_DATALESS = 0x40000000
# Displaced files wait in the work directory for one writer scan, so each scan
# settles many swaps. A scan costs tens of milliseconds, and a first run over a
# large tree can swap millions of files, so one scan per file could add a day.
# The file bound stays well under launchd's default 256 open-file limit, since
# every pending swap holds a dir fd. The time bound caps how long a swap waits
# before its batch's settlement starts, give or take one step in progress (see
# _Swaps.settle_due).
SETTLE_MAX_PENDING = 128
SETTLE_MAX_SECONDS = 0.25
# How often to redo the full scan that also walks every process's memory map. It
# takes seconds, so it cannot run per batch, and a file mapped writable since
# the last one, with its descriptor closed, goes unseen until the next.
WRITER_MAP_REFRESH_SECONDS = 300.0
# Enough to identify a pattern. A failure hitting every process would otherwise
# print the whole process table into a nightly log.
BLIND_REPORT_MAX = 20
# Files per task handed to the inspection threads, so that the pool's own overhead
# is paid per chunk rather than per stat.
INSPECT_CHUNK = 64
# Tasks queued per thread. The bound keeps inspection close behind the apply, so a
# huge report is not all queued in memory and a result is seconds old at most.
INSPECT_QUEUE_PER_WORKER = 4
# The apply prints nothing per file by default, so without this a healthy run of
# an hour looks the same in the log as a hung one.
PROGRESS_SECONDS = 60.0


def _human(n: int) -> str:
    f = float(n)
    # Step down the sub-TiB units; anything still >= 1024 after GiB falls
    # through to TiB (the last unit, so no overflow past it).
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(f) < 1024.0:
            return f"{f:.1f} {unit}"
        f /= 1024.0
    return f"{f:.1f} TiB"


def _human_duration(seconds: int) -> str:
    """A scan duration for the run summary: bare seconds under a minute, then
    Mm SSs, then Hh MMm. Whole seconds is all the wrapper's `date +%s` scan
    timing resolves -- plenty for a sweep measured in minutes."""
    if seconds < 60:
        return f"{seconds}s"
    minutes, secs = divmod(seconds, 60)
    if minutes < 60:
        return f"{minutes}m{secs:02d}s"
    hours, minutes = divmod(minutes, 60)
    return f"{hours}h{minutes:02d}m"


def _same_content_fd(fa: int, fb: int, bufsize: int = 1 << 20) -> bool:
    """True if the two open fds hold identical bytes. Reads from the fds
    directly so the answer reflects the bytes right now (no stat-signature
    cache, unlike filecmp.cmp)."""
    if os.fstat(fa).st_size != os.fstat(fb).st_size:
        return False
    os.lseek(fa, 0, os.SEEK_SET)
    os.lseek(fb, 0, os.SEEK_SET)
    while True:
        ca = os.read(fa, bufsize)
        cb = os.read(fb, bufsize)
        if ca != cb:
            return False
        if not ca:
            return True


def _extent_map(fd: int) -> tuple[int, tuple[tuple[int, int], ...]] | None:
    """(device id, full extent map) of the file's storage, or None if the layout
    cannot be determined. The map is the ordered tuple of (device_offset, run)
    segments backing the file from byte 0 to EOF, a hole written as (_HOLE, run)
    since it holds no blocks.

    Two files share ALL their storage IFF they are on the same device and their
    maps are equal: a physical block belongs to exactly one allocation, so an
    equal device offset for every data extent proves the two reference the same
    blocks (a clone), never a coincidence, and equal holes line up the gaps. This
    generalizes the earlier single-whole-file-extent check -- a fragmented or
    sparse clone is recognized too, so a re-run leaves it alone instead of
    re-cloning it and re-counting its size as reclaimed. The proof stays
    one-directional: any difference, or any segment we cannot map, falls back to
    cloning -- the check only ever fails to prove sharing, never asserts sharing
    that isn't there. A clone whose later range was CoW-broken by an
    identical-bytes rewrite (still byte-identical, so fclones groups it) has a
    diverged extent at a different device offset, so its map differs and it is
    cloned, re-sharing the broken range.

    The device id leads the result because a device offset is meaningful only
    within its device: two independent files on different volumes can share an
    offset by coincidence, so only an equal device makes equal offsets proof. The
    wrapper's `--one-fs` already keeps each group on one volume, but the engine
    runs on arbitrary fclones JSON, so the identity carries the device rather than
    assuming it.

    None (clone normally) covers an empty file and any extent the kernel will not
    map: a transparently compressed (decmpfs) file whose bytes live in an xattr,
    not the data fork (ENOTSUP), a SIP-protected file, ERANGE, etc. fcntl-only: it
    maps extents and never read()s, so it will not fault a dataless iCloud file
    down from the cloud (that download hazard is on the clone/verify path)."""
    st = os.fstat(fd)
    if st.st_size == 0:
        return None
    segments: list[tuple[int, int]] = []
    offset = 0
    while offset < st.st_size:
        # IN: contigbytes = bytes left to map; devoffset = the file offset to map
        # from. OUT: contigbytes = the contiguous run at that offset; devoffset =
        # its physical device offset, negative for a hole.
        buf = struct.pack(_LOG2PHYS_FMT, 0, st.st_size - offset, offset)
        try:
            res = fcntl.fcntl(fd, F_LOG2PHYS_EXT, buf)
        except OSError:
            return None  # ENOTSUP (compressed / SIP-protected), ERANGE, ... -> unknown
        _flags, run, devoff = struct.unpack(_LOG2PHYS_FMT, res)
        if run <= 0:
            return None  # no forward progress -> the map cannot be trusted
        segments.append((_HOLE if devoff < 0 else devoff, run))
        offset += run
    # The walk must land exactly on EOF; a run that overshot means the mapping
    # disagrees with the size we stat'd, so the map cannot be trusted.
    if offset != st.st_size:
        return None
    return (st.st_dev, tuple(segments))


def _extent_map_of(path: FullPath) -> tuple[int, tuple[tuple[int, int], ...]] | None:
    """_extent_map for a path: open it read-only -- refusing a final-component
    symlink -- and map it, returning None on any open failure (gone, no
    permission, a symlink raced in after the lstat). O_NOFOLLOW (not
    O_NOFOLLOW_ANY) keeps this probe working on every macOS version, as the
    dry-run must: it is read-only and fails safe to "clone normally", so it does
    not need the apply path's stronger any-component guard."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except OSError:
        return None
    try:
        return _extent_map(fd)
    finally:
        os.close(fd)


def _is_dataless(st_flags: int) -> bool:
    """True if st_flags marks a cloud-evicted (dataless) file -- one whose bytes
    live in the cloud and would be faulted back down by any read(). Reading or
    cloning it would re-download deliberately-evicted content, so callers skip
    it. Detected from the flag alone (a stat field), never by touching data."""
    return bool(st_flags & SF_DATALESS)


def _inspect_workers(
    read: Callable[[str], int | None] = apfs_syscalls.sysctl_int,
) -> int:
    """How many threads inspect files: one per efficiency core, or 1 on a Mac
    without them. The scheduled run is a background job that macOS keeps on those
    cores, so more threads than that would only wait on each other, and a run
    started by hand stays out of the way of whatever else the Mac is doing.
    perflevel0 is the fastest level, so the last one is the slowest whichever
    number of levels a chip has."""
    levels = read("hw.nperflevels")
    if levels is None or levels < 2:
        return 1
    return max(1, read(f"hw.perflevel{levels - 1}.logicalcpu") or 1)


def inspect_workers() -> int:
    """_inspect_workers, for lib/prefilter.py, whose directory listing waits on
    the disk the same way and runs as the same background job."""
    return _inspect_workers()


class _Inspected(NamedTuple):
    """What one file looked like when a thread read it, which may no longer be
    true by the time the apply reaches it. Only good for deciding to leave a file
    alone: dedupe_group looks again before changing anything."""

    st: os.stat_result | None
    error: OSError | None
    extent_map: tuple[int, tuple[tuple[int, int], ...]] | None


def _inspect(path: FullPath) -> _Inspected:
    """The read-only look at a file, safe to run on any thread since it shares no
    state. Threads help because the system calls, where the time goes, release the
    GIL. Dataless files are never opened, since nothing is gained by touching a
    file the apply will skip."""
    try:
        st = os.lstat(path)
    except OSError as e:
        return _Inspected(None, e, None)
    if not stat.S_ISREG(st.st_mode) or _is_dataless(st.st_flags):
        return _Inspected(st, None, None)
    return _Inspected(st, None, _extent_map_of(path))


def _inspect_chunk(paths: Sequence[FullPath]) -> list[_Inspected]:
    return [_inspect(p) for p in paths]


def _inspect_stream(paths: Iterable[FullPath], workers: int) -> Iterator[_Inspected]:
    """_inspect of each path, in order, reading ahead on worker threads."""
    if workers <= 1:
        yield from map(_inspect, paths)
        return
    remaining = iter(paths)
    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        queue: collections.deque[concurrent.futures.Future[list[_Inspected]]] = (
            collections.deque()
        )
        while True:
            while len(queue) < workers * INSPECT_QUEUE_PER_WORKER:
                chunk = list(itertools.islice(remaining, INSPECT_CHUNK))
                if not chunk:
                    break
                queue.append(pool.submit(_inspect_chunk, chunk))
            if not queue:
                return
            yield from queue.popleft().result()


def _inspect_groups(
    groups: Sequence[list[FullPath]],
    workers: int,
    before_each: Callable[[], None],
) -> Iterator[tuple[list[FullPath], list[_Inspected]]]:
    """Each group with its files' inspections, in report order. The stream is by
    file rather than by group because one group can hold most of a report, and
    per-group tasks would leave that group on a single thread. before_each runs
    before each inspection is taken, since gathering a large group can take
    long and each take is at most one wait on a worker."""
    stream = _inspect_stream(itertools.chain.from_iterable(groups), workers)
    for files in groups:
        inspected: list[_Inspected] = []
        for _ in files:
            before_each()
            inspected.append(next(stream))
        yield files, inspected


class SkipKind(enum.Enum):
    """Why a duplicate was left untouched, classified at the point of the skip.
    Knowing the reason there lets the run summary break skips down -- and advise
    on the one the user can fix -- without re-parsing log lines. Definition order
    is the order the summary lists them."""

    PERMISSION = "permission"
    SYMLINK = "symlink"
    HARD_LINKED = "hardlink"
    CHANGED = "changed"
    IN_USE = "in_use"
    UNVERIFIED = "unverified"
    DATALESS = "dataless"
    PROTECTED = "protected"
    UNREADABLE = "unreadable"
    KEPT = "kept"


# How each skip reason reads in the summary breakdown -- phrased for someone
# scanning a nightly log, not the raw errno the --verbose per-file line keeps.
_SKIP_LABEL: dict[SkipKind, str] = {
    SkipKind.PERMISSION: "unreadable (privacy protection or permissions)",
    SkipKind.SYMLINK: "reached through a symlinked path component",
    SkipKind.HARD_LINKED: "hard-linked elsewhere (a clone would break the link)",
    SkipKind.CHANGED: "changed between the scan and the clone",
    SkipKind.IN_USE: "open for writing by another process",
    SkipKind.UNVERIFIED: "not tried: the run stopped replacing files (see the warning below)",
    SkipKind.DATALESS: "cloud-evicted (a clone would re-download them)",
    SkipKind.PROTECTED: "protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical (left as they are)",
    SkipKind.UNREADABLE: "could not be examined",
    SkipKind.KEPT: "could not be settled or cleaned up (kept in the work directory, see the warnings above)",
}


def _oserror_kind(e: OSError) -> SkipKind:
    """Bucket a filesystem OSError for the skip summary. EPERM/EACCES is the
    privacy-protection / permission case -- the only one the user can act on (by
    granting Full Disk Access); ELOOP is O_NOFOLLOW_ANY refusing a symlinked path
    component; anything else is lumped as unreadable."""
    if e.errno in (errno.EPERM, errno.EACCES):
        return SkipKind.PERMISSION
    if e.errno == errno.ELOOP:
        return SkipKind.SYMLINK
    return SkipKind.UNREADABLE


class _Skips:
    """Running tally of duplicates left untouched, by reason (see SkipKind).

    On a broad run the skips are the bulk of the output and most -- privacy-
    protected paths above all -- are nothing to act on one file at a time, so by
    default they are counted here and reported as an advised summary rather than
    streamed. --verbose restores the per-file line. `path` is the resolvable
    FullPath, never the dirfd-relative Basename the syscalls use, so a --verbose
    line names the file rather than an ambiguous basename -- the regression that
    branding exists to prevent."""

    def __init__(self, log: Log, verbose: bool) -> None:
        self._log = log
        self._verbose = verbose
        self.counts: dict[SkipKind, int] = {}

    def add(self, kind: SkipKind, path: FullPath, detail: str) -> None:
        self.counts[kind] = self.counts.get(kind, 0) + 1
        if self._verbose:
            self._log(f"skip {_display_path(path)}: {detail}")

    def total(self) -> int:
        return sum(self.counts.values())


class _Progress:
    """Periodic progress lines for a run that otherwise says nothing until its
    summary. A percentage, not a time remaining: a report starts with its biggest
    files, so the early rate says little about the rest of the run."""

    def __init__(
        self,
        total: int,
        swaps: "_Swaps | None",
        skips: _Skips,
        log: Log,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._total = total
        self._swaps = swaps
        self._skips = skips
        self._log = log
        self._clock = clock
        self._done = 0
        self._started = clock()
        self._next = self._started + PROGRESS_SECONDS

    def advance(self, files: int) -> None:
        self._done += files
        now = self._clock()
        if now < self._next:
            return
        self._next = now + PROGRESS_SECONDS
        cloned = "" if self._swaps is None else f", {self._swaps.cloned} cloned"
        self._log(
            f"progress: {self._done} of {self._total} files checked "
            f"({self._done * 100 // self._total}%){cloned}, "
            f"{self._skips.total()} skipped, "
            f"{_human_duration(int(now - self._started))} elapsed"
        )


class _FileId(NamedTuple):
    """A sampled identity that lets settlement recognize many changes.

    The swap itself changes ctime, so it cannot be part of this comparison.
    """

    ino: int
    mtime_ns: int
    size: int


def _file_id(st: os.stat_result) -> _FileId:
    return _FileId(st.st_ino, st.st_mtime_ns, st.st_size)


def _file_id_at(name: Basename, dirfd: int) -> _FileId | None:
    """The id of whatever name holds right now, or None if nothing does."""
    try:
        return _file_id(os.stat(name, dir_fd=dirfd, follow_symlinks=False))
    except FileNotFoundError:
        return None


def _doubt(held: bool, reliable: bool, name: str) -> str:
    """Why name, which failed its settlement checks, may hold a write."""
    if held:
        return f"a process had {name} open for writing"
    if not reliable:
        return f"processes could not be checked for writers to {name}"
    return f"{name} changed"


class _Swap(NamedTuple):
    """One swap waiting for the writer scan. The clone is at dup and the original
    is displaced to tmp in the work directory. It owns dirfd. at is when it was
    made, on the monotonic clock."""

    canonical: FullPath
    dup: FullPath
    dirfd: int
    dup_name: Basename
    tmp_name: Basename
    dev: int
    displaced: _FileId
    clone: _FileId
    logical: int
    allocated: int
    space: str
    at: float


class _Swaps:
    """The apply: swaps duplicates in and settles them against scans for
    writers. Totals live here because a batch outlives the group that started
    it. The rules, which docs/architecture.md#concurrent-writers explains:

    1. A swap puts a clone at the duplicate's path and moves the original into
       the work directory, where it is pending until its batch is scanned.
    2. A scan is reliable unless it could not list processes or, as root,
       could not read one (writer_scan.WriterScan.reliable).
    3. The first unreliable scan ends swapping for the run, which exits 71.
    4. A batch is settled against one scan of descriptors made after its
       swaps. The look before a swap, which also walks memory maps and is
       redone every WRITER_MAP_REFRESH_SECONDS, is made with nothing pending
       and only decides what may be swapped.
    5. An original is deleted only if the scan was reliable, saw no writer on
       it, and it is unchanged, its bytes compared while the path holds the
       clone.
    6. Otherwise, while the path holds the clone, the original is put back,
       and the clone is deleted only if the scan was reliable, saw no writer
       on it, and it is unchanged. Whatever is neither deleted nor put back
       stays in the work directory, with a warning that says why and names it.
    7. A batch is scanned once it holds SETTLE_MAX_PENDING swaps or its oldest
       has waited SETTLE_MAX_SECONDS (settle_due), which the run checks before
       each duplicate and before it takes each file's inspection.
    """

    def __init__(
        self,
        work_fd: int,
        work_dir: FullPath,
        verbose: bool,
        skips: _Skips,
        log: Log,
        emit: Emit,
    ) -> None:
        self._work_fd = work_fd
        self._work_dir = work_dir
        self._verbose = verbose
        self._skips = skips
        self._log = log
        self._emit = emit
        self._pending: list[_Swap] = []
        self._writers: set[tuple[int, int]] = set()
        self._next_look = 0.0
        self.cloned = 0
        self.reclaimed_logical = 0
        self.reclaimed_allocated = 0
        # Other users' processes, which a run without root cannot read.
        self.unread: dict[int, writer_scan.BlindSpot] = {}
        # What the scan that ended swapping could not read; empty until then.
        self.stopped: list[writer_scan.BlindSpot] = []

    def refuses(self, dup: FullPath, st: os.stat_result) -> bool:
        """True, with the skip recorded, if dup must not be swapped: the run
        has stopped swapping, or the last look saw a process holding st's
        inode for writing. Checking before the swap cannot be the guarantee,
        since a writer can arrive just after it, but it spares a held file the
        swap and catches a mapping whose descriptor is closed, which only the
        look walks memory maps to find."""
        now = time.monotonic()
        if now >= self._next_look:
            # The look takes seconds, and pending swaps would wait it out, so
            # it is made with nothing pending (rule 4).
            self.flush()
            if not self.stopped:
                self._writers = self._scan(maps=True)
            self._next_look = now + WRITER_MAP_REFRESH_SECONDS
        if self.stopped:
            self._skips.add(
                SkipKind.UNVERIFIED, dup, "not swapped: the run stopped replacing files"
            )
            return True
        if (st.st_dev, st.st_ino) in self._writers:
            self._skips.add(SkipKind.IN_USE, dup, "open for writing by another process")
            return True
        return False

    def swap_in(
        self,
        canonical: FullPath,
        dirfd: int,
        dup: FullPath,
        dst: os.stat_result,
        space: str,
    ) -> None:
        """Swap a clone of canonical in at dup. Every privileged step is anchored
        on dirfd and the work fd -- clonefileat/openat/renameatx_np, never a
        re-resolved path -- so a local user who owns the parent directory cannot
        swap a path component to redirect the clone, the metadata copy, or the
        swap into somewhere they do not already control. The fd-relative syscalls
        address the duplicate by its basename; skip records use the full dup path
        so a failure on a whole-/Users run names the actual file, not just an
        ambiguous basename -- a distinction the Basename/FullPath types now
        enforce. Takes ownership of dirfd."""
        dup_name = Basename(os.path.basename(dup))
        tmp_name = Basename(".apfsdedupe-" + secrets.token_hex(16))
        swapped = False
        # Set once this swap's clone exists: only a clone it made is its to
        # remove, so no failure before that point touches the work directory.
        made = False
        try:
            # The protection check again, on the files as they are now: the
            # inspection that last passed it can be seconds old, and a clone made
            # for a protected file could not be removed (see _protected).
            try:
                with apfs_syscalls.open_fd(dup_name, os.O_RDONLY, dirfd) as look_fd:
                    locked = _locked_fd(look_fd)
                if locked is None and (
                    os.stat(canonical, follow_symlinks=False).st_flags
                    & apfs_syscalls.LOCKED_FLAGS
                ):
                    locked = f"its canonical {_display_path(canonical)} is now immutable or undeletable"
            except OSError as e:
                self._skips.add(_oserror_kind(e), dup, str(e))
                return
            if locked is not None:
                self._skips.add(
                    SkipKind.PROTECTED, dup, f"{locked}; skipped without cloning"
                )
                return
            try:
                # Clone first: tmp is a frozen copy-on-write snapshot of
                # canonical's *current* bytes, so a write to canonical after this
                # point cannot change what we install.
                apfs_syscalls.clonefileat(canonical, self._work_fd, tmp_name)
            except OSError as e:
                self._skips.add(_oserror_kind(e), dup, str(e))
                return
            made = True
            try:
                with (
                    apfs_syscalls.open_fd(dup_name, os.O_RDONLY, dirfd) as src_fd,
                    apfs_syscalls.open_fd(tmp_name, os.O_RDWR, self._work_fd) as dst_fd,
                ):
                    # dst is what the checks before this judged, refuses among
                    # them, and the path may hold another file by now.
                    if not os.path.samestat(os.fstat(src_fd), dst):
                        self._skips.add(
                            SkipKind.CHANGED,
                            dup,
                            "replaced since it was checked; left as it is",
                        )
                        return
                    # Re-compare the exact bytes we are about to install (tmp)
                    # against the duplicate's *current* bytes, right before the
                    # swap -- the check that closes the scan-to-apply window.
                    # Never act on a match that went stale.
                    if not _same_content_fd(dst_fd, src_fd):
                        self._skips.add(
                            SkipKind.CHANGED,
                            dup,
                            f"changed since scan, no longer identical to {_display_path(canonical)}",
                        )
                        return
                    # Last look, on the very file whose metadata the clone takes.
                    locked = _locked_fd(src_fd)
                    if locked is not None:
                        self._skips.add(
                            SkipKind.PROTECTED, dup, f"{locked}; left as it is"
                        )
                        return
                    apfs_syscalls.copy_metadata(
                        src_fd, dst_fd
                    )  # the duplicate's own metadata (incl. ACL)
                    displaced = _file_id(os.fstat(src_fd))
                    clone = _file_id(os.fstat(dst_fd))
                apfs_syscalls.swap(self._work_fd, tmp_name, dirfd, dup_name)  # atomic
                swapped = True
            except apfs_syscalls.TimesNotSet as e:
                # An ACL entry copied onto the clone denies changing its
                # attributes, which no grant of disk access would change.
                self._skips.add(SkipKind.PROTECTED, dup, f"{e}; left as it is")
                return
            except OSError as e:
                # Immutable, deny-ACL, permission, cross-device, ... -- fail safe.
                self._skips.add(_oserror_kind(e), dup, str(e))
                return
        finally:
            if not swapped:
                # Remove the leftover clone. Past the swap, tmp is the original
                # and only _settle may touch it. A protection added in the
                # instant after the last check can still refuse this; the run
                # says so rather than leave the clone unexplained.
                if made:
                    try:
                        os.unlink(tmp_name, dir_fd=self._work_fd)
                    except FileNotFoundError:
                        pass
                    except OSError as e:
                        self._log(
                            f"warning: {_display_path(dup)}: could not remove the unused clone "
                            f"{_display_path(self._work_dir)}/{tmp_name}: {e}"
                        )
                os.close(dirfd)
        self._pending.append(
            _Swap(
                canonical,
                dup,
                dirfd,
                dup_name,
                tmp_name,
                dst.st_dev,
                displaced,
                clone,
                dst.st_size,
                _allocated_bytes(dst),
                space,
                time.monotonic(),
            )
        )

    def settle_due(self) -> None:
        """Scan and settle the batch if it is full or its oldest swap has waited
        SETTLE_MAX_SECONDS. The run asks before each duplicate and before it
        takes each file's inspection, so a batch's settlement starts at most
        that long after its oldest swap plus the one step in progress: a
        duplicate's own steps, of which its clone and byte compares take
        longest for a large file, or a wait for an inspection result. With
        threaded inspection, the first result waits for the whole worker chunk.
        The settlement itself then compares each swap's bytes in turn, so a
        swap also waits for the compares before it. A look adds nothing, since
        the batch is settled before it."""
        if self._pending and (
            len(self._pending) >= SETTLE_MAX_PENDING
            or time.monotonic() - self._pending[0].at >= SETTLE_MAX_SECONDS
        ):
            self.flush()

    def flush(self) -> None:
        """Settle every pending swap against one writer scan after all swaps.

        A new open at the swapped path reaches the clone. A late hard link
        can still reach the displaced inode.
        """
        if self._pending:
            self._scan(maps=False)

    def _scan(self, maps: bool) -> set[tuple[int, int]]:
        """Scan for writers, settle every pending swap against the result, and
        return the files it found held. Only a batch's scan has swaps to
        settle, since the look is made after the batch is settled."""
        scan = writer_scan.scan_writers(maps=maps)
        reliable = scan.reliable
        if reliable:
            self.unread.update((spot.pid, spot) for spot in scan.blind)
        else:
            # Whatever made the scan unusable is likely to last, so a later
            # swap could only be put back, and each swap and undo is a window
            # in which a write to the file can be lost. The next run tries
            # again; a retry within this one would be a policy for a fault
            # that should not happen at all.
            self.stopped = sorted(scan.blind)
            self._log(
                "warning: a scan for open files could not be relied on, so this run "
                "replaces no more files. Each file it swapped and cannot verify is "
                "put back or kept, with a warning naming what to check, and the "
                "summary says what could not be checked."
            )
        for s in self._pending:
            try:
                self._settle(s, scan.files, reliable)
            except OSError as e:
                self._keep(s, f"could not settle it: {e}")
            finally:
                os.close(s.dirfd)
        self._pending.clear()
        return scan.files

    def _settle(self, s: _Swap, writers: set[tuple[int, int]], reliable: bool) -> None:
        original_held = (s.dev, s.displaced.ino) in writers
        clone_held = (s.dev, s.clone.ino) in writers
        original_clean = (
            reliable
            and not original_held
            and _file_id_at(s.tmp_name, self._work_fd) == s.displaced
        )
        path_is_clone = _file_id_at(s.dup_name, s.dirfd) == s.clone
        compared = original_clean and path_is_clone
        if compared:
            # The ids cannot see a write through a mapping, which reaches mtime
            # late, so the bytes get the last word.
            with (
                apfs_syscalls.open_fd(s.tmp_name, os.O_RDONLY, self._work_fd) as tmp_fd,
                apfs_syscalls.open_fd(s.dup_name, os.O_RDONLY, s.dirfd) as dup_fd,
            ):
                original_clean = _same_content_fd(tmp_fd, dup_fd)
        if original_clean:
            os.unlink(s.tmp_name, dir_fd=self._work_fd)
            if path_is_clone:
                if self._verbose:
                    self._emit(
                        f"cloned {_display_path(s.canonical)} -> {_display_path(s.dup)}  ({s.space})"
                    )
                self.cloned += 1
                self.reclaimed_logical += s.logical
                self.reclaimed_allocated += s.allocated
            else:
                # The saved clone state no longer describes the live path.
                self._skips.add(
                    SkipKind.CHANGED, s.dup, "written after the swap; left as written"
                )
        elif not path_is_clone:
            why = _doubt(original_held, reliable, "the original")
            self._keep(s, f"the path changed during the swap, and {why}")
        # Sampled again before a rollback: a file saved over the path since the
        # first sample is what the compare read, and rolling back would move
        # that save off its path. A compare that read it shows nothing about
        # the original.
        elif _file_id_at(s.dup_name, s.dirfd) != s.clone:
            why = (
                "the original was kept"
                if compared
                else _doubt(original_held, reliable, "the original")
            )
            self._keep(s, f"the path changed during settlement, and {why}")
        else:
            apfs_syscalls.swap(self._work_fd, s.tmp_name, s.dirfd, s.dup_name)
            # The id shows only writes already made. A descriptor opened on the
            # clone while it was at the path can write after this, and an
            # unlinked clone would take those writes with it.
            if (
                reliable
                and not clone_held
                and _file_id_at(s.tmp_name, self._work_fd) == s.clone
            ):
                os.unlink(s.tmp_name, dir_fd=self._work_fd)
                self._skips.add(
                    SkipKind.IN_USE if original_held else SkipKind.CHANGED,
                    s.dup,
                    "changed or held open during the swap; restored",
                )
            else:
                why = _doubt(clone_held, reliable, "the clone")
                self._keep(s, f"the original was put back, and {why}")

    def _keep(self, s: _Swap, why: str) -> None:
        """Point the operator to the work path when settlement cannot finish."""
        self._log(
            f"warning: {_display_path(s.dup)}: {why}. "
            f"Check {_display_path(self._work_dir)}/{s.tmp_name}; "
            f"it may hold data that is not at that path."
        )
        self._skips.add(SkipKind.KEPT, s.dup, why)

    def blind_report(self, skipped: int) -> list[str]:
        """What the run could not check, for the summary, in terms of what it
        means: why it stopped replacing files, if it did, which is a fault
        worth reading for anyone, and the cost of the processes a run without
        root could not read, which is expected."""
        lines: list[str] = []
        if self.stopped:
            lines.append(
                "warning: a scan for open files could not be relied on, so this run "
                "stopped replacing files:"
            )
            lines += [
                f"  pid {spot.pid} ({spot.name}): {spot.reason}"
                if spot.pid
                else f"  {spot.reason}"
                for spot in self.stopped[:BLIND_REPORT_MAX]
            ]
            if len(self.stopped) > BLIND_REPORT_MAX:
                lines.append(f"  ...and {len(self.stopped) - BLIND_REPORT_MAX} more")
            lines.append(
                "  Each swap it could not verify has a warning above naming a file in "
                f"the work directory to check, and {skipped} more files were left as "
                "they were, so this run may have reclaimed less."
            )
            lines.append(
                "  This should not happen. A failure that keeps happening is worth "
                "investigating: please report it with the lines above."
            )
        if self.unread:
            lines.append(
                f"note: not running as root, so {len(self.unread)} processes could not "
                "be read to check for open files."
            )
            lines.append(
                "      A file one of them is writing could lose data. A run with sudo is "
                "expected to read every process, and stops and says so if it cannot."
            )
        return lines


class _GroupResult(NamedTuple):
    """What dedupe_group did with one group. cloned/reclaimed_* are this run's
    work; already_shared_* are duplicates that were already clones from an
    earlier run and were left untouched -- the latter are the "space earlier runs
    already saved" the summary reports alongside this run's reclaim."""

    cloned: int
    reclaimed_logical: int
    reclaimed_allocated: int
    already_shared: int
    already_shared_logical: int
    already_shared_allocated: int


def _allocated_bytes(st: os.stat_result) -> int:
    """Allocated bytes reported by stat(2). This is the number closest to the
    space a clone can return for sparse or compressed duplicates; st_size remains
    useful as the logical duplicate payload size, but can overstate disk reclaim."""
    return st.st_blocks * 512


def _space_detail(logical: int, allocated: int) -> str:
    """User-facing storage report: allocated first, logical second. Allocated is
    the best estimate of freed disk blocks; logical is the duplicate byte count
    fclones grouped."""
    return f"{_human(allocated)} allocated ({_human(logical)} logical)"


def _clone_candidate(
    dup: FullPath, dst: os.stat_result, cst: os.stat_result, skips: _Skips
) -> bool:
    """True if dup, as dst describes it, could be cloned from the canonical. The
    check dedupe_group runs on an inspection and again on a fresh lstat."""
    if not stat.S_ISREG(dst.st_mode):
        return False
    # A dataless (cloud-evicted) duplicate would be faulted down from the
    # cloud by the content re-verify (which read()s it) or the clone. Skip it
    # rather than re-download evicted content (backstop to the scan exclude).
    if _is_dataless(dst.st_flags):
        skips.add(
            SkipKind.DATALESS,
            dup,
            "dataless (cloud-evicted); skipped to avoid forcing a download",
        )
        return False
    # dup and canonical are already the same inode (fclones listed two names
    # for one file, or they are hard links to each other): nothing to
    # reclaim, and cloning would needlessly split them. Leave them intact.
    if (dst.st_dev, dst.st_ino) == (cst.st_dev, cst.st_ino):
        return False
    # dup has more than one link, so another path (outside this group) also
    # names its inode. Cloning over this name would break that hard link --
    # silently turning two names for one inode into two independent files --
    # and reclaim nothing, since the other link still pins the inode's
    # blocks. Skip it (in dry-run too, so the projection matches apply)
    # rather than break a link or miscount st_size as reclaimable.
    if dst.st_nlink > 1:
        skips.add(
            SkipKind.HARD_LINKED,
            dup,
            f"hard-linked ({dst.st_nlink} links); "
            f"cloning would break the link and reclaim nothing",
        )
        return False
    return True


def _locked_fd(fd: int) -> str | None:
    """Why the file open on fd is protected against being replaced, or None."""
    if os.fstat(fd).st_flags & apfs_syscalls.LOCKED_FLAGS:
        return "immutable or undeletable"
    if apfs_syscalls.denies_delete_fd(fd):
        return "an ACL entry denies deleting it"
    return None


def _protected(
    dup: FullPath,
    dst: os.stat_result,
    canonical: FullPath,
    canonical_locked: bool,
    skips: _Skips,
) -> bool:
    """True, with the skip recorded, if making a clone for dup would leave one
    that cannot be removed. The clone takes dup's metadata, flags and ACL
    included, and clonefile(2) gives it the canonical's flags; when either file
    is protected the swap is refused, and so would be the clone's removal. So
    nothing is made. The tool never clears a flag or overrides an ACL."""
    if canonical_locked:
        skips.add(
            SkipKind.PROTECTED,
            dup,
            f"its canonical {_display_path(canonical)} is immutable or undeletable; "
            "skipped without cloning",
        )
        return True
    if dst.st_flags & apfs_syscalls.LOCKED_FLAGS:
        skips.add(
            SkipKind.PROTECTED, dup, "immutable or undeletable; skipped without cloning"
        )
        return True
    try:
        denied = apfs_syscalls.denies_delete(dup)
    except OSError as e:
        skips.add(_oserror_kind(e), dup, f"cannot read its ACL: {e}")
        return True
    if denied:
        skips.add(
            SkipKind.PROTECTED,
            dup,
            "an ACL entry denies deleting it; skipped without cloning",
        )
        return True
    return False


def dedupe_group(
    files: list[FullPath],
    inspected: Sequence[_Inspected],
    swaps: _Swaps | None,
    skips: _Skips,
    emit: Emit,
) -> _GroupResult:
    """Clone files[1:] from files[0], or with swaps None plan to. Returns a
    _GroupResult, whose cloned and reclaimed figures are the plan's: an apply's
    are counted on swaps as each batch settles. inspected holds _inspect of each
    of files.

    Two output channels: emit() carries the report a user keeps and goes to
    stdout, so `> plan.txt` captures it. In a dry-run that is the per-file plan,
    always emitted -- it is the whole deliverable. In --apply it is a per-file
    `cloned` line emitted only under --verbose: on a broad nightly apply those
    lines are the bulk of the log (one per cloned file) while the run summary
    already reports the totals, so they are opt-in. Skips are tallied by reason on
    `skips` for the run summary; the per-file skip line likewise goes to stderr
    only under --verbose (see _Skips).

    A duplicate with the same full extent map as the canonical, on the same
    device, was cloned on an earlier run; it is counted in already_shared (and
    its size in already_shared_bytes) and left untouched -- in apply and dry-run
    alike, so a re-run reclaims nothing new and the dry-run projection of an
    already-deduped tree shows ~0 reclaimable -- instead of pointlessly rebuilding
    the same sharing and churning the inode."""
    canonical = files[0]
    cst = inspected[0].st
    if cst is None:
        e = cast("OSError", inspected[0].error)
        skips.add(_oserror_kind(e), canonical, f"cannot stat (skipping group): {e}")
        return _GroupResult(0, 0, 0, 0, 0, 0)
    if not stat.S_ISREG(cst.st_mode):
        return _GroupResult(0, 0, 0, 0, 0, 0)
    # A dataless (cloud-evicted) canonical holds no local bytes; cloning from it
    # would fault the whole file down from the cloud. Skip the group rather than
    # re-download deliberately-evicted content -- the wrapper already keeps the
    # cloud roots out of the scan, this guards a cached/standalone run.
    if _is_dataless(cst.st_flags):
        skips.add(
            SkipKind.DATALESS,
            canonical,
            "dataless (cloud-evicted); skipping group to avoid forcing a download",
        )
        return _GroupResult(0, 0, 0, 0, 0, 0)
    # A locked canonical makes a locked clone (see _protected); duplicates that
    # already share its storage are still counted below.
    canonical_locked = bool(cst.st_flags & apfs_syscalls.LOCKED_FLAGS)

    # The canonical's full extent map, computed once (None if it is compressed,
    # empty, or otherwise unmappable -- which disables the check, cloning every
    # duplicate as before). A duplicate with the same map on the same device is
    # already a full clone; see _extent_map for why an equal map proves whole-file
    # sharing, fragmented and sparse files included.
    canonical_map = inspected[0].extent_map

    cloned = 0
    reclaimed_logical = 0
    reclaimed_allocated = 0
    already_shared = 0
    already_shared_logical = 0
    already_shared_allocated = 0
    for dup, seen in zip(files[1:], inspected[1:], strict=True):
        if swaps is not None:
            swaps.settle_due()
        dst = seen.st
        if dst is None:
            e = cast("OSError", seen.error)
            skips.add(_oserror_kind(e), dup, str(e))
            continue
        if not _clone_candidate(dup, dst, cst, skips):
            continue
        # Already cloned on an earlier run? The same full extent map on the same
        # device means dup and canonical share ALL their storage, so re-cloning
        # would only churn the inode and reclaim nothing. Count it as
        # already-saved and skip -- in dry-run too, so the projection matches a
        # real re-run. A partially CoW-broken clone has a divergent extent, so its
        # map differs and it is cloned normally.
        if canonical_map is not None and seen.extent_map == canonical_map:
            already_shared += 1
            already_shared_logical += dst.st_size
            already_shared_allocated += _allocated_bytes(dst)
            continue
        if _protected(dup, dst, canonical, canonical_locked, skips):
            continue

        space = _space_detail(dst.st_size, _allocated_bytes(dst))
        if swaps is None:
            emit(
                f"would clone {_display_path(canonical)} -> {_display_path(dup)}  ({space})"
            )
            cloned += 1
            reclaimed_logical += dst.st_size
            reclaimed_allocated += _allocated_bytes(dst)
            continue
        # This file is about to be changed, and the inspection could be seconds
        # old. refuses goes by inode, and only it catches a writer that mapped a
        # file and closed the fd, so the look has to be current; the cost is small
        # because most duplicates never reach this line.
        try:
            dst = os.lstat(dup)
        except OSError as e:
            skips.add(_oserror_kind(e), dup, str(e))
            continue
        if not _clone_candidate(dup, dst, cst, skips):
            continue
        # Protection is checked again inside swap_in, on the opened duplicate
        # and the canonical, just before the clone; a path check here would
        # close no window that one leaves open.
        if swaps.refuses(dup, dst):
            continue

        # Anchor the apply on a fd for the duplicate's parent directory.
        # clonefile(2) follows symlinks in the destination *path*, so doing the
        # clone/rename by path in a user-writable directory lets a local user
        # redirect a root clone into an arbitrary same-volume location (a
        # privilege escalation). Acquiring the parent fd with no symlink in any
        # component, then resolving every step against that fd
        # (clonefileat/openat/renameatx_np in _Swaps.swap_in), means a swapped path
        # component cannot redirect them. See docs/architecture.md
        # "Symlink-safe, fd-anchored apply".
        try:
            dirfd = apfs_syscalls.open_parent_dir(dup)
        except OSError as e:
            skips.add(_oserror_kind(e), dup, f"cannot open parent dir: {e}")
            continue
        swaps.swap_in(canonical, dirfd, dup, dst, space)
    return _GroupResult(
        cloned,
        reclaimed_logical,
        reclaimed_allocated,
        already_shared,
        already_shared_logical,
        already_shared_allocated,
    )


def _supports_symlink_safe_clone(mac_ver: str) -> bool:
    """True if mac_ver (e.g. '15.0', '26.5') is macOS 15 or newer -- the first
    release whose <sys/clonefile.h> defines CLONE_NOFOLLOW_ANY, which the apply's
    source-path symlink safety depends on. On older systems that flag bit is
    silently ignored (clonefile follows the symlink), reopening the source-path
    race. O_NOFOLLOW_ANY alone is older (macOS 11), but CLONE_NOFOLLOW_ANY is
    the binding constraint, so 15 is the floor. An empty or unparseable version
    fails closed.

    macOS dropped the 10.x scheme at 11, so every supported release is a whole
    major (11, 12, ... 15, 26); the floor is therefore just major >= 15."""
    try:
        major = int(mac_ver.split(".")[0])
    except (AttributeError, ValueError):
        return False
    return major >= 15


# Missing the scanner's second layer of escaping changes which path we inspect.
_PATH_ESCAPE = re.compile(rb"\\(?:[\\tnr]|x[0-9A-Fa-f]{2})?")
_ESCAPED_BYTES = {b"\\\\": b"\\", b"\\t": b"\t", b"\\n": b"\n", b"\\r": b"\r"}


def _path_byte(match: re.Match[bytes]) -> bytes:
    token = match[0]
    if token == b"\\":
        raise ValueError("invalid fclones path escape")
    if token.startswith(b"\\x"):
        return binascii.unhexlify(token[2:])
    return _ESCAPED_BYTES[token]


def _decode_fclones_path(path: str) -> FullPath:
    # Unix fclones uses STFU-8's byte encoder, so hex escapes represent bytes
    # even when they are outside ASCII. JSON has already been decoded.
    if "\\" in path:
        path = os.fsdecode(_PATH_ESCAPE.sub(_path_byte, os.fsencode(path)))
    if "\0" in path:
        raise ValueError("NUL in fclones path")
    return FullPath(path)


class _FclonesGroup(TypedDict):
    files: list[str]


class _FclonesStats(TypedDict, total=False):
    redundant_file_size: int
    redundant_file_count: int


class _SharedGroup(TypedDict):
    files: list[FullPath]


class _SharedReport(TypedDict):
    withheld: int
    groups: list[_SharedGroup]


def merge_shared(
    groups: list[list[FullPath]], shared: Sequence[list[FullPath]]
) -> list[list[FullPath]]:
    """The report's groups with the prefilter's withheld clones put back. Each
    shared set is [offered, withheld...]: fclones hashed only the first, so the rest
    join whichever group that file landed in, or, if fclones found it no duplicate
    besides them, form a group of their own. Membership is the prefilter's claim
    that the files are byte-identical (they read one data stream; see
    lib/prefilter.py); dedupe_group still maps each one, and an apply still
    compares the bytes before changing anything."""
    rest = {s[0]: s[1:] for s in shared if len(s) >= 2}
    merged = [list(g) for g in groups]
    for g in merged:
        extra: list[FullPath] = []
        for f in g:
            extra.extend(rest.pop(f, []))
        g.extend(extra)
    merged.extend([offered, *withheld] for offered, withheld in rest.items())
    return merged


# EX_TEMPFAIL, from <sysexits.h>: the exit status --report-busy asks for.
BUSY_STATUS = 75
# EX_OSERR, from <sysexits.h>: an apply that stopped replacing files because a
# scan for open files could not be relied on. Nothing is wrong with what it
# did, but it is not the run a status of 0 promises, and a caller that sees
# only the status has no warning to read.
UNVERIFIED_STATUS = 71


def main() -> int:
    """The engine's entry point. The work directory's descriptor, and with it the
    lock that keeps another apply out of the scope, is released however the run
    ends, so a caller running the engine again in the same process can lock it
    again."""
    held: list[int] = []
    try:
        return _main(held)
    finally:
        for fd in held:
            os.close(fd)


def _main(held: list[int]) -> int:
    p = argparse.ArgumentParser(
        description="Apply APFS-clone deduplication from an fclones JSON report read on stdin."
    )
    p.add_argument(
        "--apply",
        action="store_true",
        help="actually clone duplicates (default: dry-run, changes nothing)",
    )
    p.add_argument(
        "--work-dir",
        type=FullPath,
        default=None,
        help="private directory for clones and displaced files, on the same "
        "volume as the files being deduped (required with --apply)",
    )
    # apfs-dedupe.sh only: a run stopped because another run is applying with the
    # same work directory exits BUSY_STATUS rather than 0, so the wrapper knows
    # nothing was applied. Not part of the engine's own interface.
    p.add_argument("--report-busy", action="store_true", help=argparse.SUPPRESS)
    p.add_argument(
        "--verbose",
        action="store_true",
        help="print a line per cloned file (in --apply) and per skipped file "
        "(default: an --apply run prints just the summary; a dry-run always "
        "prints its full plan)",
    )
    # Scan stats supplied by the wrapper, which is what runs fclones: it times the
    # scan and reads the files-considered count from fclones' log. Optional and
    # hidden -- they are a wrapper->engine seam, not for direct use; run on
    # hand-built JSON without them and the summary just omits the scan line.
    p.add_argument("--scan-seconds", type=int, default=None, help=argparse.SUPPRESS)
    p.add_argument("--files-scanned", type=int, default=None, help=argparse.SUPPRESS)
    # The prefilter's withheld clone sets (lib/prefilter.py --shared-out), another
    # wrapper->engine seam.
    p.add_argument("--shared", type=FullPath, default=None, help=argparse.SUPPRESS)
    args = p.parse_args()

    # Authoritative apply-mode safety gate: the engine -- not just the shell
    # wrapper, which can be bypassed -- refuses to run where CLONE_NOFOLLOW_ANY
    # would be silently ignored and reopen the symlink race.
    if args.apply and not _supports_symlink_safe_clone(platform.mac_ver()[0]):
        print(
            "error: --apply requires macOS 15+ for symlink-safe cloning "
            "(CLONE_NOFOLLOW_ANY, absent before macOS 15).",
            file=sys.stderr,
        )
        return 1

    swaps_work_fd = -1
    if args.apply:
        if args.work_dir is None:
            print("error: --apply requires --work-dir.", file=sys.stderr)
            return 1
        work_display = _display_path(args.work_dir)
        try:
            swaps_work_fd = apfs_syscalls.open_work_dir(args.work_dir)
            held.append(swaps_work_fd)
            # Two applies over one scope would share this directory, where each
            # keeps the originals it has displaced. The lock is held on this
            # descriptor until the process ends; a run that finds it held stops
            # before it looks inside or swaps anything. It keeps out engines that
            # take it, on the directory as it is: an older engine does not, and
            # a directory replaced during a run is a different one to lock.
            try:
                fcntl.flock(swaps_work_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print(
                    "note: another apfs-dedupe run is applying in this scope (it holds "
                    f"{work_display}); this run did nothing.",
                    file=sys.stderr,
                )
                return BUSY_STATUS if args.report_busy else 0
            if not writer_scan.writer_scan_works(swaps_work_fd):
                print(
                    "error: the writer probe could not verify open file and writable mapping "
                    "detection. Refusing to apply because a swap could lose a writer's data.",
                    file=sys.stderr,
                )
                return 1
            leftovers = os.listdir(swaps_work_fd)
        except OSError as e:
            print(
                f"error: cannot use work directory {work_display}: {e}",
                file=sys.stderr,
            )
            return 1
        if leftovers:
            print(
                f"note: {len(leftovers)} file(s) in {work_display} were left by an interrupted "
                "run or a warning, or belong to a run still in progress. They are not "
                "deleted automatically: once no apfs-dedupe run is using this directory, "
                "check them, then remove them. A process that was writing one may still "
                "hold it open and write more, so leave such a file until that process has "
                "released it (lsof on the file is one way to look for holders).",
                file=sys.stderr,
            )

    try:
        report = json.load(sys.stdin)
        groups = [
            [_decode_fclones_path(path) for path in g.get("files", [])]
            for g in cast("list[_FclonesGroup]", report.get("groups", []))
        ]
    except (ValueError, TypeError) as e:
        print(f"error: could not parse fclones JSON report: {e}", file=sys.stderr)
        return 1

    stats = cast("_FclonesStats", report.get("header", {}).get("stats", {}))
    shared: list[_SharedGroup] = []
    withheld = 0
    if args.shared is not None:
        try:
            with open(args.shared, encoding="utf-8") as f:
                shared_report = cast("_SharedReport", json.load(f))
            shared = shared_report["groups"]
            withheld = shared_report["withheld"]
        except (OSError, ValueError, KeyError, TypeError) as e:
            print(
                f"error: could not read prefilter report {_display_path(args.shared)}: {e}",
                file=sys.stderr,
            )
            return 1

    # Two channels: the report a user keeps -> stdout, so `> plan.txt` captures it
    # (the dry-run plan and the summary always; per-file `cloned` lines in --apply
    # only under --verbose); progress and per-file skip lines -> stderr.
    def log(msg: str) -> None:
        print(msg, file=sys.stderr)

    def emit(msg: str) -> None:
        print(msg)

    # Skips are tallied by reason and reported in the summary; a per-file line
    # goes to stderr only under --verbose, since on a broad run they are the bulk
    # of the output and mostly not actionable file-by-file.
    skips = _Skips(log, args.verbose)
    swaps = (
        _Swaps(swaps_work_fd, args.work_dir, args.verbose, skips, log, emit)
        if args.apply
        else None
    )

    total_cloned = 0
    total_reclaimed_logical = 0
    total_reclaimed_allocated = 0
    total_already_shared = 0
    total_already_shared_logical = 0
    total_already_shared_allocated = 0
    file_groups = merge_shared(
        [group for group in groups if len(group) >= 2], [g["files"] for g in shared]
    )
    file_count = sum(map(len, file_groups))
    workers = _inspect_workers()
    if file_count:
        # fclones logs as it goes and this stage is otherwise silent, so without
        # this line a run looks stalled from the moment fclones exits.
        log(
            f"checking {file_count} files in {len(file_groups)} groups "
            f"on {workers} thread{'s' if workers != 1 else ''}..."
        )
    progress = _Progress(file_count, swaps, skips, log)
    settle_due = swaps.settle_due if swaps is not None else lambda: None
    for files, inspected in _inspect_groups(file_groups, workers, settle_due):
        gr = dedupe_group(files, inspected, swaps, skips, emit)
        total_cloned += gr.cloned
        total_reclaimed_logical += gr.reclaimed_logical
        total_reclaimed_allocated += gr.reclaimed_allocated
        total_already_shared += gr.already_shared
        total_already_shared_logical += gr.already_shared_logical
        total_already_shared_allocated += gr.already_shared_allocated
        progress.advance(len(files))
    if swaps is not None:
        swaps.flush()
        total_cloned += swaps.cloned
        total_reclaimed_logical += swaps.reclaimed_logical
        total_reclaimed_allocated += swaps.reclaimed_allocated

    # Lead with the scan stats the wrapper supplied (files it considered, how long
    # the scan took). Omitted when the engine is run directly on hand-built JSON;
    # the duration can stand alone if the files count could not be read.
    if args.scan_seconds is not None:
        if args.files_scanned is not None:
            print(
                f"scanned: {args.files_scanned + withheld} files in "
                f"{_human_duration(args.scan_seconds)}"
            )
        else:
            print(f"scan completed in {_human_duration(args.scan_seconds)}")

    found = stats.get("redundant_file_size")
    if found is not None:
        print(
            f"duplicates found by fclones: {_human(found)} logical "
            f"in {stats.get('redundant_file_count', '?')} files"
        )
    if withheld:
        print(
            f"not re-hashed: {withheld} files already sharing storage with an identical file"
        )
    # Space earlier runs already saved: duplicates we found still sharing
    # storage from a prior clone, left untouched this run (see dedupe_group).
    if total_already_shared:
        print(
            "already saved by earlier clones: "
            f"{_space_detail(total_already_shared_logical, total_already_shared_allocated)} "
            f"across {total_already_shared} files"
        )
    verb = "reclaimed" if args.apply else "would reclaim"
    print(
        f"{verb}: {_space_detail(total_reclaimed_logical, total_reclaimed_allocated)} "
        f"across {total_cloned} files"
    )

    # Skips, broken down by reason rather than streamed per-file (see _Skips).
    # Advise only on the permission case -- the one a user can fix, by granting
    # Full Disk Access -- since the rest (hard links, cloud-evicted, ...) are
    # expected and not actionable.
    if skips.total():
        width = len(str(max(skips.counts.values())))
        print(f"skipped: {skips.total()} files")
        for kind in SkipKind:
            n = skips.counts.get(kind, 0)
            if n:
                print(f"  {n:>{width}}  {_SKIP_LABEL[kind]}")
        if skips.counts.get(SkipKind.PERMISSION):
            print(
                "  to include privacy-protected folders (Desktop, Documents, "
                "Downloads, ...), run apfs-dedupe yourself from a terminal with "
                "Full Disk Access; a scheduled run cannot reach them"
            )
        if not args.verbose:
            print("  re-run with --verbose to list every skipped file")
    if swaps is not None:
        for line in swaps.blind_report(skips.counts.get(SkipKind.UNVERIFIED, 0)):
            print(line)
        if swaps.stopped:
            return UNVERIFIED_STATUS
    return 0


if __name__ == "__main__":
    sys.exit(main())
