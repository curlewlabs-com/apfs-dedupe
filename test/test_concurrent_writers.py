#!/usr/bin/env python3
"""Races the apply against a real writer, at the moments a run cannot control.

Each case guards the rule the apply exists to keep: a run never destroys a
write. The gaps are microseconds wide, so a test cannot hit them by timing;
instead it wraps the engine's swap and scan to do the writer's work at the exact
instant it matters, then lets the real code decide. Writers are separate
processes wherever being seen by the process scan is the point.

Run by test/test.sh, as the invoking user.
"""

import contextlib
import ctypes
import errno
import os
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable, Generator
from pathlib import Path
from typing import Any
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "lib"))
import apfs_syscalls
import apply as engine
import writer_scan

OLD = b"same bytes\n" * 400
NEW = b"NEW BYTES FROM THE WRITER\n"
HOLD_OPEN = """
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND)
print("ready", flush=True)
sys.stdin.readline()
os.write(fd, sys.argv[2].encode())
os.close(fd)
"""
# libc's mmap rather than Python's, which keeps a dup of the fd for the life of the
# mapping. That fd would be found by the per-batch scan, leaving this writer unable
# to show the one thing it is here for: a mapping with no fd at all.
MAP = """
import ctypes, mmap, os, signal, sys
libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
libc.mmap.argtypes = (ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int64)
fd = os.open(sys.argv[1], os.O_RDWR)
addr = libc.mmap(None, os.fstat(fd).st_size, mmap.PROT_READ | mmap.PROT_WRITE,
                 mmap.MAP_SHARED, fd, 0)
os.close(fd)
"""
MAP_WRITABLE = (
    MAP
    + """
print("ready", flush=True)
sys.stdin.readline()
ctypes.memmove(addr, sys.argv[2].encode(), len(sys.argv[2]))
"""
)
# With every descriptor closed it cannot say it is ready, so it stops itself.
MAP_WITH_NO_FDS = (
    MAP
    + """
os.closerange(0, os.sysconf("SC_OPEN_MAX"))
os.kill(os.getpid(), signal.SIGSTOP)
"""
)
failed = 0


def check(label: str, ok: bool, detail: str = "") -> None:
    global failed
    print(
        f"{'PASS' if ok else 'FAIL'}: writers: {label}{' (' + detail + ')' if detail and not ok else ''}"
    )
    failed += 0 if ok else 1


class Writer:
    """A separate process, so the scan sees it the way it sees any other."""

    def __init__(self, program: str, path: Path) -> None:
        self.proc = subprocess.Popen(
            [sys.executable, "-c", program, str(path), NEW.decode()],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        assert self.proc.stdout is not None and self.proc.stdout.readline() == "ready\n"

    def write_and_exit(self) -> None:
        self.proc.communicate("go\n")


class Fixture:
    def __init__(self, root: Path, name: str) -> None:
        self.dir = root / name
        (self.dir / "a").mkdir(parents=True)
        (self.dir / "b").mkdir()
        self.canonical, self.dup = self.dir / "a" / "f", self.dir / "b" / "f"
        self.canonical.write_bytes(OLD)
        self.dup.write_bytes(OLD)
        self.work_dir = engine.FullPath(str(self.dir / ".work"))
        self.work_fd = apfs_syscalls.open_work_dir(self.work_dir)
        self.logged: list[str] = []
        self.skips = engine._Skips(self.logged.append, False)
        self.swaps = engine._Swaps(
            self.work_fd,
            self.work_dir,
            False,
            self.skips,
            self.logged.append,
            lambda _: None,
        )

    def run(self) -> None:
        paths = [engine.FullPath(str(self.canonical)), engine.FullPath(str(self.dup))]
        engine.dedupe_group(
            paths,
            [engine._inspect(p) for p in paths],
            self.swaps,
            self.skips,
            lambda _: None,
        )
        self.swaps.flush()

    def run_two(self) -> None:
        """run, then a second duplicate, with a look before each swap and no
        batch due by count or time in between."""
        later = self.dir / "b" / "g"
        later.write_bytes(OLD)
        saved = engine.SETTLE_MAX_SECONDS, engine.WRITER_MAP_REFRESH_SECONDS
        engine.SETTLE_MAX_SECONDS, engine.WRITER_MAP_REFRESH_SECONDS = 3600.0, 0.0
        try:
            paths = [engine.FullPath(str(p)) for p in [self.canonical, self.dup, later]]
            engine.dedupe_group(
                paths,
                [engine._inspect(p) for p in paths],
                self.swaps,
                self.skips,
                lambda _: None,
            )
            self.swaps.flush()
        finally:
            engine.SETTLE_MAX_SECONDS, engine.WRITER_MAP_REFRESH_SECONDS = saved

    def kept(self) -> list[bytes]:
        return [(self.dir / ".work" / n).read_bytes() for n in self.work_files()]

    def path_has_write(self) -> bool:
        return NEW in self.dup.read_bytes()

    def work_files(self) -> list[str]:
        return os.listdir(self.work_fd)

    def skipped(self, kind: "engine.SkipKind") -> bool:
        return self.skips.counts.get(kind, 0) == 1


real_scan_writers = writer_scan.scan_writers


def with_hooks(
    before_swap: Callable[[], None] | None = None,
    before_scan: Callable[[], None] | None = None,
    scan: Callable[[bool], Any] | None = None,
) -> Callable[[], None]:
    """Fire a writer's action once, just before the engine's next swap or scan.
    Returns the function that restores the engine."""
    real_swap, real_scan = apfs_syscalls.swap, writer_scan.scan_writers
    fired = {"swap": False, "scan": False}

    def swap(*a: Any) -> None:
        if before_swap and not fired["swap"]:
            fired["swap"] = True
            before_swap()
        real_swap(*a)

    def scanner(maps: bool) -> Any:
        if before_scan and not maps and not fired["scan"]:
            fired["scan"] = True
            before_scan()
        return scan(maps) if scan else real_scan(maps)

    apfs_syscalls.swap, writer_scan.scan_writers = swap, scanner

    def restore() -> None:
        apfs_syscalls.swap, writer_scan.scan_writers = real_swap, real_scan

    return restore


@contextlib.contextmanager
def euid(uid: int) -> Generator[None]:
    """Run as uid, as far as the engine can tell."""
    real = os.geteuid
    os.geteuid = lambda: uid
    try:
        yield
    finally:
        os.geteuid = real


def scan_unlisted(maps: bool) -> writer_scan.WriterScan:
    """The engine's own scan, on a system that will not list its processes:
    libproc returns 0 with errno set."""

    def refuse(*_: Any) -> int:
        ctypes.set_errno(errno.ENOMEM)
        return 0

    with mock.patch.object(writer_scan.libsystem, "proc_listpids", refuse):
        return real_scan_writers(maps)


@contextlib.contextmanager
def map_walk_refused(pid: int) -> Generator[None]:
    """The native call that walks pid's memory map fails, as a refusal would."""
    real = writer_scan.libsystem.proc_pidinfo

    def pidinfo(target: int, flavor: int, *rest: Any) -> int:
        if target == pid and flavor == writer_scan.PROC_PIDREGIONPATHINFO:
            ctypes.set_errno(errno.EPERM)
            return 0
        return real(target, flavor, *rest)

    with mock.patch.object(writer_scan.libsystem, "proc_pidinfo", pidinfo):
        yield


@contextlib.contextmanager
def times_refused(error: int) -> Generator[None]:
    """Setting a clone's creation time fails with error, as libsystem reports it."""

    def refuse(*_: Any) -> int:
        ctypes.set_errno(error)
        return -1

    with mock.patch.object(apfs_syscalls.libsystem, "fsetattrlist", refuse):
        yield


def replace(path: Path) -> None:
    """What `git checkout` does to a tracked file."""
    path.unlink()
    path.write_bytes(NEW)


def write_in_place(path: Path) -> None:
    with path.open("r+b") as f:
        f.write(NEW)


def main() -> int:
    root = Path(tempfile.mkdtemp(prefix="apfsdedupe-writers.", dir="/private/tmp"))
    try:
        # Control: with no writer the apply must still reclaim. Every guard below
        # could otherwise pass by refusing to do anything at all.
        f = Fixture(root, "control")
        before = f.dup.stat().st_ino
        f.run()
        check("control: an idle duplicate is cloned", f.dup.stat().st_ino != before)
        check("control: the bytes are intact", f.dup.read_bytes() == OLD)
        check("control: reclaim is counted", f.swaps.cloned == 1)
        check("control: nothing left in the work directory", f.work_files() == [])

        # A reader is not a risk: it keeps the old inode, whose bytes match. Treating
        # one as a writer would leave most of a busy tree unreclaimed.
        f = Fixture(root, "reader")
        before = f.dup.stat().st_ino
        with f.dup.open("rb"):
            f.run()
        check("a reader does not stop the clone", f.dup.stat().st_ino != before)

        # The temp must never appear beside the file: on a git checkout that reads
        # as an untracked file and fails a clean-tree check.
        f = Fixture(root, "no-temp")
        seen: list[str] = []
        restore = with_hooks(before_swap=lambda: seen.extend(os.listdir(f.dup.parent)))
        f.run()
        restore()
        check(
            "no temp file appears in the duplicate's directory",
            seen == ["f"],
            str(seen),
        )

        # A writer holding the file when the run starts, the realistic case: logs
        # and databases. A swap would send everything it writes to an unlinked file.
        f = Fixture(root, "held-from-start")
        before = f.dup.stat().st_ino
        w = Writer(HOLD_OPEN, f.dup)
        f.run()
        w.write_and_exit()
        check("held open from the start: left alone", f.dup.stat().st_ino == before)
        check("held open from the start: reported", f.skipped(engine.SkipKind.IN_USE))
        check("held open from the start: its later write lands", f.path_has_write())

        # A writer arriving after the pre-check, the gap no check before the swap
        # can close. It must be caught after the swap, where the answer cannot go
        # stale. Without the undo its write goes to a deleted file.
        f = Fixture(root, "held-after-precheck")
        before = f.dup.stat().st_ino
        ws: list[Writer] = []
        restore = with_hooks(before_swap=lambda: ws.append(Writer(HOLD_OPEN, f.dup)))
        f.run()
        restore()
        ws[0].write_and_exit()
        check("opened after the pre-check: undone", f.dup.stat().st_ino == before)
        check("opened after the pre-check: its later write lands", f.path_has_write())
        check("opened after the pre-check: nothing left over", f.work_files() == [])

        # A write through a mapping whose fd is closed has no fd for a scan to find.
        f = Fixture(root, "mapped")
        before = f.dup.stat().st_ino
        w = Writer(MAP_WRITABLE, f.dup)
        f.run()
        w.write_and_exit()
        check(
            "mapped writable with its fd closed: left alone",
            f.dup.stat().st_ino == before,
        )
        check("mapped writable with its fd closed: its write lands", f.path_has_write())

        # The race that started this: a git pull replaces the file after the compare
        # and before the swap. A plain rename put the old bytes back over the pull.
        f = Fixture(root, "replace-in-gap")
        restore = with_hooks(before_swap=lambda: replace(f.dup))
        f.run()
        restore()
        check(
            "replaced between compare and swap: the new file survives",
            f.dup.read_bytes() == NEW,
        )
        check(
            "replaced between compare and swap: nothing left over", f.work_files() == []
        )

        # A file saved over the path after settlement found the clone there, but
        # before the byte compare, is what the compare reads, and its bytes
        # differ. Rolling back on the first sample would move that save into
        # the work directory and put the older original back at its path.
        f = Fixture(root, "saved-before-the-compare")
        save_inode: list[int] = []
        real_id_at = engine._file_id_at

        def save_after_sample(name: Any, dirfd: int) -> Any:
            found = real_id_at(name, dirfd)
            if name == f.dup.name and not save_inode:
                saving = f.dir / "b" / "f.saving"
                saving.write_bytes(NEW)
                os.replace(saving, f.dup)
                save_inode.append(f.dup.stat().st_ino)
            return found

        engine._file_id_at = save_after_sample
        f.run()
        engine._file_id_at = real_id_at
        check(
            "saved over the path before the compare: the save stays at its path",
            save_inode == [f.dup.stat().st_ino] and f.dup.read_bytes() == NEW,
            f"{save_inode} {f.dup.stat().st_ino}",
        )
        # The compare read the save, so the warning cannot blame the original.
        check(
            "saved over the path before the compare: the original is kept, with a warning that says so",
            f.kept() == [OLD]
            and f.skipped(engine.SkipKind.KEPT)
            and any(
                m.startswith("warning:")
                and "the path changed during settlement, and the original was kept" in m
                for m in f.logged
            ),
            f"{f.skips.counts} {f.logged}",
        )

        # A denied attribute change is the ACL case, counted as protected since
        # Full Disk Access is no remedy for it. Any other failure to set the
        # creation time, a disk error say, keeps its ordinary classification
        # rather than pass for a protection.
        for error, kind in [
            (errno.EACCES, engine.SkipKind.PROTECTED),
            (errno.EIO, engine.SkipKind.UNREADABLE),
        ]:
            name = errno.errorcode[error]
            f = Fixture(root, f"times-{name}")
            before = f.dup.stat().st_ino
            with times_refused(error), mock.patch.object(f.skips, "_verbose", True):
                f.run()
            check(
                f"creation time refused with {name}: counted as {kind.value}, file untouched, the operation named",
                f.skips.counts == {kind: 1}
                and f.dup.stat().st_ino == before
                and f.work_files() == []
                and any("cannot set the creation time" in m for m in f.logged),
                f"{f.skips.counts} {f.work_files()} {f.logged}",
            )

        f = Fixture(root, "write-in-gap")
        restore = with_hooks(before_swap=lambda: write_in_place(f.dup))
        f.run()
        restore()
        check("written in place in the gap: the write survives", f.path_has_write())

        # Bytes changed while every stat field still matches, as a late-flushed
        # mapping can leave them. Only the byte compare can see this.
        f = Fixture(root, "same-stat")
        real_id = engine._file_id

        def blind_id(st: os.stat_result) -> "engine._FileId":
            return engine._FileId(st.st_ino, 0, st.st_size)

        def rewrite_same_size() -> None:
            displaced = f.dir / ".work" / f.work_files()[0]
            displaced.write_bytes(OLD.replace(b"same", b"SAME", 1))

        engine._file_id = blind_id
        restore = with_hooks(before_scan=rewrite_same_size)
        f.run()
        restore()
        engine._file_id = real_id
        check(
            "changed with identical stat: restored by the byte compare",
            f.dup.read_bytes().startswith(b"SAME"),
        )

        # A write to the path after the swap is the newest version and needs no
        # rescue; undoing here would be what loses it.
        f = Fixture(root, "written-after-swap")
        restore = with_hooks(before_scan=lambda: replace(f.dup))
        f.run()
        restore()
        check("replaced after the swap: the new file stands", f.dup.read_bytes() == NEW)
        check("replaced after the swap: not counted as reclaimed", f.swaps.cloned == 0)
        check("replaced after the swap: nothing left over", f.work_files() == [])

        # Two writers, one on each side of the swap: neither can be preferred, so
        # the only safe outcome is keeping both and telling a person.
        f = Fixture(root, "two-writers")

        def both() -> None:
            (f.dir / ".work" / f.work_files()[0]).write_bytes(b"OTHER WRITER\n")
            replace(f.dup)

        restore = with_hooks(before_scan=both)
        f.run()
        restore()
        kept = [(f.dir / ".work" / n).read_bytes() for n in f.work_files()]
        check("two writers: the path's version stands", f.dup.read_bytes() == NEW)
        check(
            "two writers: the other version is kept",
            kept == [b"OTHER WRITER\n"],
            str(kept),
        )
        check("two writers: a warning names it", any("warning:" in m for m in f.logged))

        # A writer that opens the path after the swap holds the clone, and may not
        # write until the swap has been undone. Unlinking the clone then sends that
        # write to a file with no name, and the unchanged clone gives no sign of it;
        # only the scan knows the writer is there.
        f = Fixture(root, "clone-held")
        before = f.dup.stat().st_ino
        ws = []
        restore = with_hooks(
            before_swap=lambda: write_in_place(f.dup),
            before_scan=lambda: ws.append(Writer(HOLD_OPEN, f.dup)),
        )
        f.run()
        restore()
        ws[0].write_and_exit()
        kept = [(f.dir / ".work" / n).read_bytes() for n in f.work_files()]
        check(
            "clone held open at the undo: the original is restored",
            f.dup.stat().st_ino == before
            and f.dup.read_bytes() == NEW + OLD[len(NEW) :],
        )
        check(
            "clone held open at the undo: its later write is kept",
            kept == [OLD + NEW],
            str([k[-len(NEW) :] for k in kept]),
        )
        check(
            "clone held open at the undo: a warning names the kept file",
            any("warning:" in m and n in m for m in f.logged for n in f.work_files()),
            str(f.logged),
        )
        check(
            "clone held open at the undo: counted as kept",
            f.skipped(engine.SkipKind.KEPT),
        )

        # A look takes seconds, so the swaps pending when one is due are settled
        # first, against a descriptor scan made after them: every swap settles
        # against a scan made after it, and the look only decides what may be
        # swapped. A writer that opens a file during the look then finds either
        # a settled file, at the first duplicate's path, where its write simply
        # lands, or one not yet swapped, at the second, whose settlement scan
        # sees it and puts the original back.
        f = Fixture(root, "settled-before-the-look")
        pending_at_look: list[list[str]] = []
        ws = []

        def open_during_look(maps: bool) -> Any:
            if maps:
                pending_at_look.append(f.work_files())
            scan = real_scan_writers(maps)
            if maps and len(pending_at_look) == 2:
                ws.extend(Writer(HOLD_OPEN, p) for p in [f.dup, f.dir / "b" / "g"])
            return scan

        restore = with_hooks(scan=open_during_look)
        f.run_two()
        restore()
        for w in ws:
            w.write_and_exit()
        check(
            "a look between two swaps: the first is settled before it",
            pending_at_look == [[], []],
            str(pending_at_look),
        )
        check(
            "a writer opening files during a look: both writes land, the swap after it put back",
            f.path_has_write()
            and NEW in (f.dir / "b" / "g").read_bytes()
            and f.swaps.cloned == 1
            and f.skipped(engine.SkipKind.IN_USE)
            and f.work_files() == [],
            f"{f.swaps.cloned} {f.skips.counts} {f.work_files()}",
        )

        # The look judges a duplicate by the inode its path held when the apply
        # sampled it. Here an application saves the second duplicate again,
        # same bytes, new inode, while the batch is settled before the look, and
        # maps the new file writable with its descriptor closed, which the look
        # finds. Swapping the new file anyway leaves it to a settlement scan of
        # descriptors, which cannot see the mapping, and the original is
        # deleted under the writer.
        f = Fixture(root, "replaced-before-the-look")
        second, saving = f.dir / "b" / "g", f.dir / "b" / "g.saving"
        ws = []
        new_inode: list[int] = []

        def save_and_map() -> None:
            saving.write_bytes(OLD)
            os.replace(saving, second)
            new_inode.append(second.stat().st_ino)
            ws.append(Writer(MAP_WRITABLE, second))

        restore = with_hooks(before_scan=save_and_map)
        f.run_two()
        restore()
        ws[0].write_and_exit()
        check(
            "replaced and mapped before the look: the mapped file stays, with its write",
            second.stat().st_ino == new_inode[0] and NEW in second.read_bytes(),
            f"{second.stat().st_ino} {new_inode}",
        )
        check(
            "replaced and mapped before the look: skipped as changed, the first swap stands",
            f.skipped(engine.SkipKind.CHANGED) and f.swaps.cloned == 1,
            f"{f.skips.counts} {f.swaps.cloned}",
        )

        # A root run that cannot read a process cannot say a file is safe to
        # delete. Nor can it say the clone is free to remove: the writer here
        # opens the path after the swap, from the process the scan could not
        # read, and writes once the original is back. An unlinked clone would
        # take that write with it.
        f = Fixture(root, "blind-root")
        before = f.dup.stat().st_ino
        spot = writer_scan.BlindSpot(4242, "stubborn-daemon", "Operation not permitted")
        ws = []
        restore = with_hooks(
            before_scan=lambda: ws.append(Writer(HOLD_OPEN, f.dup)),
            scan=lambda maps: writer_scan.WriterScan(set(), [] if maps else [spot]),
        )
        with euid(0):
            f.run()
        restore()
        ws[0].write_and_exit()
        check(
            "blind scan as root: undone, not trusted",
            f.dup.stat().st_ino == before and f.dup.read_bytes() == OLD,
        )
        check(
            "blind scan as root: the clone is kept, and a later write to it with it",
            f.kept() == [OLD + NEW],
            str([k[-len(NEW) :] for k in f.kept()]),
        )
        check(
            "blind scan as root: a warning names the kept file and says why",
            any(
                m.startswith("warning:") and n in m and "could not be checked" in m
                for m in f.logged
                for n in f.work_files()
            ),
            str(f.logged),
        )
        # The summary is where an operator starts, so it must name the process,
        # give the reason, and send them to the warnings that name what was kept.
        report = "\n".join(f.swaps.blind_report(0))
        check(
            "blind scan as root: the report names the process and the reason",
            "pid 4242 (stubborn-daemon): Operation not permitted" in report,
            report,
        )
        check(
            "blind scan as root: the report points to the per-file warnings",
            "warning above" in report,
            report,
        )
        f.swaps.stopped = [
            writer_scan.BlindSpot(pid, "p", "x") for pid in range(1, 501)
        ]
        report = "\n".join(f.swaps.blind_report(0))
        check(
            "blind scan as root: a mass failure stays readable",
            "...and 480 more" in report
            and report.count("pid ") == engine.BLIND_REPORT_MAX,
            report,
        )

        # A scan that could not list processes looked at none of them, this
        # user's own included, so its empty answer clears neither file even
        # without root. One writer holds the original from before the swap and
        # one opens the path, the clone, after it; deleting either file sends
        # its writer's next write to a file with no name.
        f = Fixture(root, "unlisted-settle")
        before = f.dup.stat().st_ino
        ws = []
        restore = with_hooks(
            before_swap=lambda: ws.append(Writer(HOLD_OPEN, f.dup)),
            before_scan=lambda: ws.append(Writer(HOLD_OPEN, f.dup)),
            scan=lambda maps: (real_scan_writers if maps else scan_unlisted)(maps),
        )
        with euid(501):
            f.run()
        restore()
        for w in ws:
            w.write_and_exit()
        check(
            "process list unreadable at settlement: the original is put back, and its writer's write lands",
            f.dup.stat().st_ino == before and f.dup.read_bytes() == OLD + NEW,
        )
        check(
            "process list unreadable at settlement: the clone is kept, with its writer's write",
            f.kept() == [OLD + NEW],
            str([k[-len(NEW) :] for k in f.kept()]),
        )
        # Without root the usual note calls blind spots normal. This one is not.
        report = "\n".join(f.swaps.blind_report(0))
        check(
            "process list unreadable at settlement: reported as a fault, with the reason",
            report.startswith("warning:") and os.strerror(errno.ENOMEM) in report,
            report,
        )

        # A look that cannot be relied on stops the run with nothing pending:
        # the batch before it was settled against its own scan, which could be
        # relied on, so the first swap stands, and the second is not tried.
        f = Fixture(root, "unlisted-look")
        looks: list[int] = []

        def second_look_unlisted(maps: bool) -> Any:
            looks.extend([1] * maps)
            return (scan_unlisted if len(looks) == 2 else real_scan_writers)(maps)

        restore = with_hooks(scan=second_look_unlisted)
        f.run_two()
        restore()
        check(
            "look unlisted after a swap: the swap settled first stands",
            f.swaps.cloned == 1 and f.work_files() == [],
            f"{f.swaps.cloned} {f.work_files()}",
        )
        check(
            "look unlisted after a swap: the second file not tried, the stop said once",
            f.skipped(engine.SkipKind.UNVERIFIED)
            and not f.skips.counts.get(engine.SkipKind.KEPT)
            and len([m for m in f.logged if m.startswith("warning:")]) == 1,
            f"{f.skips.counts} {f.logged}",
        )

        # The look is the only scan that walks memory maps, so a process whose
        # map walk fails may hold a mapping no later scan finds. The scan that
        # settles reads every process here and sees no writer: trusting it
        # deletes the original this writer maps, and its write with it. The
        # walk fails at the native call, where a refusal would.
        f = Fixture(root, "blind-root-look")
        before = f.dup.stat().st_ino
        w = Writer(MAP_WRITABLE, f.dup)
        swapped: list[int] = []

        def as_root_but_one(maps: bool) -> Any:
            # What root would see: every process read but this one.
            with map_walk_refused(w.proc.pid):
                scan = real_scan_writers(maps)
            only = [b for b in scan.blind if b.pid == w.proc.pid]
            return writer_scan.WriterScan(scan.files, only)

        restore = with_hooks(
            before_swap=lambda: swapped.append(1), scan=as_root_but_one
        )
        with euid(0):
            f.run()
        restore()
        w.write_and_exit()
        check(
            "map walk refused before the swap as root: not swapped, and the mapped write lands",
            f.dup.stat().st_ino == before and not swapped and f.path_has_write(),
        )
        check(
            "map walk refused before the swap as root: not tried, the run stops, and says so once",
            f.skipped(engine.SkipKind.UNVERIFIED)
            and [b.pid for b in f.swaps.stopped] == [w.proc.pid]
            and len([m for m in f.logged if m.startswith("warning:")]) == 1,
            f"{f.skips.counts} {f.swaps.stopped} {f.logged}",
        )

        # After a scan that could not be relied on, a later swap could only be
        # put back too, and each swap and undo is a window in which a write to
        # the file can be lost. Nothing is swapped after it, and the run says
        # so when it happens: it can go on inspecting for hours.
        f = Fixture(root, "stop-after-unreliable")
        extra = [f.dir / "b" / f"f{i}" for i in range(3)]
        for path in extra:
            path.write_bytes(OLD)
        inodes = [path.stat().st_ino for path in extra]
        swap_calls: list[int] = []
        restore = with_hooks(
            scan=lambda maps: (real_scan_writers if maps else scan_unlisted)(maps)
        )
        apfs_swap = apfs_syscalls.swap

        def counting_swap(*a: Any) -> None:
            swap_calls.append(1)
            apfs_swap(*a)

        apfs_syscalls.swap = counting_swap
        engine.SETTLE_MAX_SECONDS, saved = 0.0, engine.SETTLE_MAX_SECONDS
        paths = [engine.FullPath(str(p)) for p in [f.canonical, *extra]]
        engine.dedupe_group(
            paths, [engine._inspect(p) for p in paths], f.swaps, f.skips, lambda _: None
        )
        f.swaps.flush()
        engine.SETTLE_MAX_SECONDS = saved
        apfs_syscalls.swap = apfs_swap
        restore()
        check(
            "after an unreliable scan: one swap and its undo, nothing after",
            len(swap_calls) == 2 and [p.stat().st_ino for p in extra] == inodes,
            str(len(swap_calls)),
        )
        check(
            "after an unreliable scan: the clone kept, the files not tried counted",
            f.skips.counts
            == {engine.SkipKind.KEPT: 1, engine.SkipKind.UNVERIFIED: len(extra) - 1},
            str(f.skips.counts),
        )
        check(
            "after an unreliable scan: one warning for the kept clone, one for the stop",
            len([m for m in f.logged if m.startswith("warning:")]) == 2,
            str(f.logged),
        )

        # Without root the same blindness is the normal case. Refusing would make a
        # per-user run reclaim nothing, so it proceeds and the summary says so.
        f = Fixture(root, "blind-user")
        before = f.dup.stat().st_ino
        restore = with_hooks(scan=lambda maps: writer_scan.WriterScan(set(), [spot]))
        with euid(501):
            f.run()
        restore()
        check("blind scan without root: proceeds", f.dup.stat().st_ino != before)
        report = "\n".join(f.swaps.blind_report(0))
        check(
            "blind scan without root: the cost is stated",
            "could lose data" in report,
            report,
        )
        check("blind scan without root: the fix is stated", "sudo" in report, report)
        check(
            "blind scan without root: not reported as a fault",
            "warning" not in report,
            report,
        )
        check(
            "no blind spots: no report",
            engine._Swaps(
                f.work_fd, f.work_dir, False, f.skips, f.logged.append, lambda _: None
            ).blind_report(0)
            == [],
        )

        # A displaced original waits in the work directory, its clone at the
        # live path, until its batch settles, and a group can hold most of a
        # report. A batch whose time is up has to be settled before the next
        # duplicate, not after the next swap, which may never come: here the
        # time runs out while a duplicate is passed over, and the next one is
        # where the original must be gone.
        f = Fixture(root, "settle-within-group")
        passed_over, after = f.dir / "b" / "g", f.dir / "b" / "h"
        passed_over.write_bytes(OLD)
        os.link(passed_over, f.dir / "b" / "g-link")
        after.write_bytes(OLD)
        waiting: list[list[str]] = []
        real_candidate = engine._clone_candidate

        def candidate(dup: str, *rest: Any) -> bool:
            if dup == str(passed_over):
                engine.SETTLE_MAX_SECONDS = 0.0
            elif dup == str(after) and not waiting:
                waiting.append(f.work_files())
            return real_candidate(engine.FullPath(dup), *rest)

        engine._clone_candidate = candidate
        engine.SETTLE_MAX_SECONDS, saved = 3600.0, engine.SETTLE_MAX_SECONDS
        paths = [
            engine.FullPath(str(p)) for p in [f.canonical, f.dup, passed_over, after]
        ]
        engine.dedupe_group(
            paths, [engine._inspect(p) for p in paths], f.swaps, f.skips, lambda _: None
        )
        f.swaps.flush()
        engine.SETTLE_MAX_SECONDS = saved
        engine._clone_candidate = real_candidate
        check(
            "time up while a duplicate is passed over: settled before the next one",
            waiting == [[]] and f.swaps.cloned == 2,
            f"{waiting} cloned={f.swaps.cloned}",
        )

        # The real scan, with no stubs, against what this process can really see.
        scan = writer_scan.scan_writers(maps=False)
        if os.geteuid() == 0:
            check(
                "real scan as root: every process readable",
                scan.blind == [],
                str(scan.blind[:3]),
            )
        else:
            check(
                "real scan without root: other users' processes are reported, with a reason",
                bool(scan.blind) and all(b.pid and b.reason for b in scan.blind),
                str(scan.blind[:3]),
            )

        # The kernel stops a list at the end of the buffer it is given, without
        # an error. A writer past that point is no writer at all to the scan, so
        # a list that fills its buffer has to be read again in full.
        f = Fixture(root, "long-lists")
        w = Writer(HOLD_OPEN, f.dup)
        # The kernel lists the newest process first, so the writer must not be.
        newer = Writer(HOLD_OPEN, f.canonical)
        held = (f.dup.stat().st_dev, f.dup.stat().st_ino)
        real_pids, real_fds = writer_scan._pids, writer_scan._fds
        writer_scan._pids = writer_scan._ListBuffer(4)
        check(
            "a process list longer than its buffer is read in full",
            held in writer_scan.scan_writers(maps=False).files,
        )
        writer_scan._pids, writer_scan._fds = real_pids, writer_scan._ListBuffer(8)
        check(
            "a descriptor list longer than its buffer is read in full",
            held in writer_scan.scan_writers(maps=False).files,
        )
        writer_scan._fds = real_fds
        w.write_and_exit()
        newer.write_and_exit()

        # A process with no descriptor open can still write through a mapping,
        # and its descriptor list is empty without an error. Taking that for a
        # process that has exited skips the map walk that would find it.
        f = Fixture(root, "no-fds")
        proc = subprocess.Popen(
            [sys.executable, "-c", MAP_WITH_NO_FDS, str(f.dup)],
            stdin=subprocess.DEVNULL,
        )
        os.waitpid(proc.pid, os.WUNTRACED)
        listed = writer_scan._fds.read(
            writer_scan.libsystem.proc_pidinfo, proc.pid, writer_scan.PROC_PIDLISTFDS, 0
        )
        mapped = (f.dup.stat().st_dev, f.dup.stat().st_ino)
        found = mapped in writer_scan.scan_writers(maps=True).files
        proc.kill()
        proc.wait()
        check(
            "a mapping in a process with no descriptors open is found",
            listed == 0 and found,
            f"listed {listed} bytes, found {found}",
        )

        # The kernel ends a map walk past the last region with EINVAL. A walk
        # that ends on another error has not seen the rest of the map, so the
        # process is one the scan could not read, not one with nothing mapped.
        f = Fixture(root, "map-walk-fails")
        w = Writer(MAP_WRITABLE, f.dup)
        with map_walk_refused(w.proc.pid):
            scan = writer_scan.scan_writers(maps=True)
        w.write_and_exit()
        check(
            "a map walk that fails is a blind spot, with the reason",
            any(
                spot.pid == w.proc.pid and os.strerror(errno.EPERM) in spot.reason
                for spot in scan.blind
            ),
            str(scan.blind[-3:]),
        )

        # The scan parses kernel structs. If they change, it must stop the run
        # rather than quietly report that nothing is open.
        f = Fixture(root, "self-check")
        check(
            "self-check passes on this macOS", writer_scan.writer_scan_works(f.work_fd)
        )
        restore = with_hooks(scan=lambda maps: writer_scan.WriterScan(set(), []))
        check(
            "self-check fails if the scan finds nothing",
            not writer_scan.writer_scan_works(f.work_fd),
        )
        restore()

        # A working descriptor scan alone cannot prove mappings are visible.
        real_scan = writer_scan.scan_writers
        restore = with_hooks(scan=lambda _maps: real_scan(maps=False))
        try:
            check(
                "self-check fails if only descriptors can be seen",
                not writer_scan.writer_scan_works(f.work_fd),
            )
        finally:
            restore()
        check("self-check leaves nothing behind", f.work_files() == [])

        # A batch must survive its group and settle all at once: many swaps, one scan.
        f = Fixture(root, "batch")
        extra = [
            f.dir / "b" / f"f{i}" for i in range(engine.SETTLE_MAX_PENDING * 2 + 3)
        ]
        for path in extra:
            path.write_bytes(OLD)
        scans: list[int] = []
        real_scan = writer_scan.scan_writers

        def counting(maps: bool) -> Any:
            if not maps:
                scans.append(1)
            return real_scan(maps)

        writer_scan.scan_writers = counting
        engine.SETTLE_MAX_SECONDS, saved = 3600.0, engine.SETTLE_MAX_SECONDS
        paths = [engine.FullPath(str(p)) for p in [f.canonical, *extra]]
        engine.dedupe_group(
            paths, [engine._inspect(p) for p in paths], f.swaps, f.skips, lambda _: None
        )
        f.swaps.flush()
        engine.SETTLE_MAX_SECONDS = saved
        writer_scan.scan_writers = real_scan
        check(
            "batch: every duplicate cloned",
            f.swaps.cloned == len(extra),
            str(f.swaps.cloned),
        )
        check(
            "batch: one scan per batch, not per file", len(scans) == 3, str(len(scans))
        )
        check("batch: nothing left over", f.work_files() == [])
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
