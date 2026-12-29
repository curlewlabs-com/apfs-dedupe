#!/usr/bin/env python3
"""The threaded inspection and the run's progress output.

Threads see files earlier than the apply acts on them, so what these cases guard
is that this never changes an outcome: the same answers as a serial run, and a
fresh look before anything is modified. Files are real because extent maps and
hard links are what is being read.

Run by test/test.sh, as the invoking user.
"""

import contextlib
import errno
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from collections.abc import Callable, Generator, Iterator
from pathlib import Path
from types import SimpleNamespace
from typing import Any

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "lib"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import apfs_syscalls
import apply as engine
import writer_scan
from test_concurrent_writers import (
    MAP_WRITABLE,
    Writer,
    real_scan_writers,
    scan_unlisted,
    with_hooks,
)

BODY = b"same bytes\n" * 400
failed = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global failed
    print(
        f"{'PASS' if ok else 'FAIL'}: inspect: {name}{' (' + detail + ')' if detail and not ok else ''}"
    )
    failed += 0 if ok else 1


def full(path: Path) -> "engine.FullPath":
    return engine.FullPath(str(path))


def fingerprint(seen: "engine._Inspected") -> tuple[int | None, int | None, Any]:
    return (
        seen.st.st_ino if seen.st else None,
        seen.error.errno if seen.error else None,
        seen.extent_map,
    )


def run_main(
    argv: list[str], report: dict[str, Any], workers: int
) -> tuple[int, str, str]:
    """engine.main in this process, because the thread count is the thing to pin."""
    out, err = io.StringIO(), io.StringIO()
    saved = sys.argv, sys.stdin, engine._inspect_workers
    sys.argv = ["apply.py", *argv]
    sys.stdin = io.StringIO(json.dumps(report))
    engine._inspect_workers = lambda *_: workers
    try:
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = engine.main()
    finally:
        sys.argv, sys.stdin, engine._inspect_workers = saved
    return rc, out.getvalue(), err.getvalue()


def test_worker_count() -> None:
    def sysctls(values: dict[str, int]) -> Any:
        return values.get

    # An Intel Mac has one level, or on older releases no such sysctl. Either way
    # it has no efficiency cores, and the run must still work.
    check("workers: no perflevels means 1", engine._inspect_workers(sysctls({})) == 1)
    check(
        "workers: a single level means 1",
        engine._inspect_workers(
            sysctls({"hw.nperflevels": 1, "hw.perflevel0.logicalcpu": 8})
        )
        == 1,
    )
    check(
        "workers: efficiency cores on a two-level chip",
        engine._inspect_workers(
            sysctls(
                {
                    "hw.nperflevels": 2,
                    "hw.perflevel0.logicalcpu": 10,
                    "hw.perflevel1.logicalcpu": 4,
                }
            )
        )
        == 4,
    )
    # Guards against reading perflevel1 as "the efficiency level" when a chip has
    # more levels than that.
    check(
        "workers: the slowest level on a three-level chip",
        engine._inspect_workers(
            sysctls(
                {
                    "hw.nperflevels": 3,
                    "hw.perflevel1.logicalcpu": 6,
                    "hw.perflevel2.logicalcpu": 2,
                }
            )
        )
        == 2,
    )
    check(
        "workers: a missing core count means 1",
        engine._inspect_workers(sysctls({"hw.nperflevels": 2})) == 1,
    )
    check("workers: this Mac gives at least 1", engine._inspect_workers() >= 1)
    check("sysctl: reads a real value", (apfs_syscalls.sysctl_int("hw.ncpu") or 0) > 0)
    check(
        "sysctl: a missing name is None",
        apfs_syscalls.sysctl_int("hw.no.such.sysctl") is None,
    )


def test_same_answers(root: Path) -> None:
    tree = root / "same"
    tree.mkdir()
    paths: list[engine.FullPath] = []
    # Enough files to cross several task boundaries, each with its own bytes so
    # that a result delivered to the wrong path shows up as a wrong map.
    for i in range(engine.INSPECT_CHUNK * 5 + 3):
        p = tree / f"f{i}"
        p.write_bytes(f"{i}\n".encode() * 2000)
        paths.append(full(p))
    (tree / "link").symlink_to(tree / "f0")
    paths[7] = full(tree / "link")
    paths[9] = full(tree / "missing")
    serial = [fingerprint(s) for s in engine._inspect_stream(paths, 1)]
    threaded = [fingerprint(s) for s in engine._inspect_stream(paths, 3)]
    check("stream: threads give the same answers in the same order", serial == threaded)
    check("stream: a missing file is reported, not raised", serial[9][1] is not None)
    check(
        "stream: a symlink is not mapped",
        serial[7][2] is None and serial[7][0] is not None,
    )
    check(
        "stream: empty input yields nothing", list(engine._inspect_stream([], 3)) == []
    )

    # One group far bigger than a task, between two small ones, because splitting
    # a stream back into groups is where an off-by-one would pair a file with the
    # wrong inspection.
    groups = [
        paths[:2],
        paths[2 : engine.INSPECT_CHUNK * 3],
        paths[engine.INSPECT_CHUNK * 3 :],
    ]
    got = list(engine._inspect_groups(groups, 3, lambda: None))
    check(
        "groups: each group comes back whole, in order",
        [files for files, _ in got] == groups and all(len(f) == len(i) for f, i in got),
    )
    check(
        "groups: inspections line up with their files",
        [fingerprint(s) for _, i in got for s in i] == serial,
    )


def test_read_ahead_is_bounded() -> None:
    pulled = 0

    def endless() -> Iterator["engine.FullPath"]:
        nonlocal pulled
        while True:
            pulled += 1
            yield engine.FullPath("/nonexistent/apfs-dedupe-test")

    stream = engine._inspect_stream(endless(), 2)
    next(stream)
    limit = 2 * engine.INSPECT_QUEUE_PER_WORKER * engine.INSPECT_CHUNK
    check(
        "read-ahead: stops at the queue bound", pulled == limit, f"{pulled} != {limit}"
    )
    # Closing the stream is what shuts its worker pool down; the engine
    # declares only an Iterator, so the generator it returns is narrowed here.
    assert isinstance(stream, Generator)
    stream.close()


def test_worker_failure_is_not_swallowed() -> None:
    def explode(_: Any) -> Any:
        raise ValueError("bug in a worker")

    real, engine._inspect = engine._inspect, explode
    try:
        list(engine._inspect_stream([engine.FullPath("/x")], 2))
        check("failure: a worker's exception reaches the run", False)
    except ValueError:
        check("failure: a worker's exception reaches the run", True)
    finally:
        engine._inspect = real


def test_threaded_run(root: Path) -> None:
    tree = root / "run"
    tree.mkdir()
    (tree / "a").write_bytes(BODY)
    (tree / "b").write_bytes(BODY)
    (tree / "c").write_bytes(b"other\n" * 900)
    subprocess.run(["cp", "-c", str(tree / "c"), str(tree / "d")], check=True)
    report = {
        "groups": [
            {"files": [str(tree / "a"), str(tree / "b")]},
            {"files": [str(tree / "c"), str(tree / "d")]},
            {"files": [str(tree / "alone")]},
        ]
    }
    work = ["--work-dir", str(tree / ".work")]

    plans = [run_main([], report, n) for n in (1, 3)]
    check(
        "dry run: threads plan the same as one", plans[0][1] == plans[1][1], plans[1][1]
    )
    rc, out, err = run_main(["--apply", *work], report, 3)
    check("apply: threaded run succeeds", rc == 0, err)
    check(
        "apply: clones the fresh duplicate only",
        "across 1 files" in out.split("reclaimed:")[1],
        out,
    )
    check(
        "apply: counts the existing clone as already saved",
        "across 1 files" in out.split("already saved")[1],
        out,
    )
    check("apply: bytes intact", (tree / "b").read_bytes() == BODY)
    check(
        "output: announces the stage, thread count included",
        "checking 4 files in 2 groups on 3 threads" in err,
        err,
    )
    check(
        "output: one thread reads as one", "on 1 thread..." in plans[0][2], plans[0][2]
    )
    check("output: stdout stays the report a user keeps", "checking" not in out)
    rc, out, _ = run_main(["--apply", *work], report, 3)
    check(
        "re-run: reclaims nothing",
        rc == 0 and "across 0 files" in out.split("reclaimed:")[1],
        out,
    )
    _, out, err = run_main(["--apply", *work], {"groups": []}, 3)
    check("output: nothing to do announces nothing", "checking" not in err, err)


def apply_with_scan(
    tree: Path, scan: Callable[[bool], Any], uid: int
) -> tuple[int, str, str, bool]:
    """engine.main --apply over two fresh pairs in tree, with the writer scan
    replaced by scan and the run's user by uid once startup is over: the work
    directory is checked against its real owner, and the startup probe, which
    makes the first two scans, needs the real one. The last value is whether
    both duplicates are still their own files."""
    tree.mkdir()
    for name in "abcd":
        (tree / name).write_bytes(BODY + b"second pair" * (name in "cd"))
    report = {
        "groups": [
            {"files": [str(tree / "a"), str(tree / "b")]},
            {"files": [str(tree / "c"), str(tree / "d")]},
        ]
    }
    before = [(tree / name).stat().st_ino for name in "bd"]
    scans: list[bool] = []
    real_euid = os.geteuid

    def scanner(maps: bool) -> Any:
        scans.append(maps)
        if len(scans) <= 2:
            return real_scan_writers(maps)
        os.geteuid = lambda: uid
        return scan(maps)

    restore = with_hooks(scan=scanner)
    try:
        rc, out, err = run_main(
            ["--apply", "--work-dir", str(tree / ".work")], report, 1
        )
    finally:
        os.geteuid = real_euid
        restore()
    untouched = [(tree / name).stat().st_ino for name in "bd"] == before
    return rc, out, err, untouched


def test_stopped_runs(root: Path) -> None:
    """A run that stopped replacing files because a scan could not be relied
    on exits 71. A caller that reads only the status, as a wrapper script or a
    job scheduler does, must not take it for a run that checked everything.
    The number is the documented one: scripts branch on it."""
    spot = writer_scan.BlindSpot(4242, "stubborn-daemon", "Operation not permitted")

    # As root, a settlement scan that could not read a process: both swaps are
    # put back, and each clone kept is named on stderr.
    tree = root / "stopped-at-settlement"
    rc, out, err, untouched = apply_with_scan(
        tree,
        lambda maps: writer_scan.WriterScan(
            real_scan_writers(maps).files, [] if maps else [spot]
        ),
        0,
    )
    kept = os.listdir(tree / ".work")
    check(
        "stopped at settlement: exits 71, with both files as they were",
        rc == 71 and untouched,
        f"{rc} {out}",
    )
    check(
        "stopped at settlement: the summary names the process, stderr each kept clone",
        "pid 4242 (stubborn-daemon)" in out
        and bool(kept)
        and all(f"{tree / '.work'}/{name}" in err for name in kept),
        out + err,
    )

    # As root, a look before a swap that could not read a process: nothing is
    # swapped on the word of a later scan that reads descriptors alone.
    tree = root / "stopped-at-look"
    rc, out, err, untouched = apply_with_scan(
        tree,
        lambda maps: writer_scan.WriterScan(
            real_scan_writers(maps).files, [spot] if maps else []
        ),
        0,
    )
    check(
        "stopped at the look: exits 71, nothing swapped",
        rc == 71 and untouched and os.listdir(tree / ".work") == [],
        f"{rc} {out}",
    )

    # Without root, one failed process list stops the run for good: the
    # second pair's look would succeed, and the run must not take it.
    tree = root / "stopped-by-the-list"
    lists: list[int] = []

    def first_list_fails(maps: bool) -> Any:
        lists.append(1)
        return (scan_unlisted if len(lists) == 1 else real_scan_writers)(maps)

    engine.WRITER_MAP_REFRESH_SECONDS, saved = 0.0, engine.WRITER_MAP_REFRESH_SECONDS
    try:
        rc, out, err, untouched = apply_with_scan(tree, first_list_fails, os.geteuid())
    finally:
        engine.WRITER_MAP_REFRESH_SECONDS = saved
    check(
        "stopped by a failed process list: exits 71, nothing swapped after it",
        rc == 71 and untouched,
        f"{rc} {out}",
    )
    check(
        "stopped by a failed process list: the summary gives the reason, stderr the stop",
        os.strerror(errno.ENOMEM) in out
        and err.count("warning: a scan for open files could not be relied on") == 1,
        out + err,
    )


def apply_timed(
    tree: Path, expire_at: str, look_at: str
) -> tuple[list[list[str]], int, str]:
    """Apply two groups, a b x and c d, where x is hard-linked and passed over,
    with the batch's time running out at expire_at: while the apply examines
    x, or while c is inspected. Returns what the work directory held when
    look_at was about to be inspected, and the run's status and output."""
    tree.mkdir()
    for name in "abxcd":
        (tree / name).write_bytes(BODY + b"second pair" * (name in "cd"))
    os.link(tree / "x", tree / "x-link")
    report = {
        "groups": [
            {"files": [str(tree / "a"), str(tree / "b"), str(tree / "x")]},
            {"files": [str(tree / "c"), str(tree / "d")]},
        ]
    }
    waiting: list[list[str]] = []
    real_candidate, real_inspect = engine._clone_candidate, engine._inspect

    def candidate(dup: "engine.FullPath", *rest: Any) -> bool:
        if dup == str(tree / expire_at) == str(tree / "x"):
            engine.SETTLE_MAX_SECONDS = 0.0
        return real_candidate(dup, *rest)

    def inspect(path: "engine.FullPath") -> "engine._Inspected":
        if path == str(tree / look_at):
            waiting.append(os.listdir(tree / ".work"))
        if path == str(tree / expire_at) == str(tree / "c"):
            engine.SETTLE_MAX_SECONDS = 0.0
        return real_inspect(path)

    engine._clone_candidate, engine._inspect = candidate, inspect
    engine.SETTLE_MAX_SECONDS, saved = 3600.0, engine.SETTLE_MAX_SECONDS
    try:
        rc, out, _ = run_main(["--apply", "--work-dir", str(tree / ".work")], report, 1)
    finally:
        engine.SETTLE_MAX_SECONDS = saved
        engine._clone_candidate, engine._inspect = real_candidate, real_inspect
    return waiting, rc, out


def test_settled_while_groups_are_fetched(root: Path) -> None:
    """A displaced original waits in the work directory, its clone at the live
    path, until its batch settles. Gathering the next group's inspections can
    take long on a large report, so a batch whose time has run out is settled
    before each inspection is taken, not only between duplicates: here once
    when the time ran out in the group before, and once when it runs out
    partway through the fetch."""
    for expire_at, look_at, when in [
        ("x", "c", "at the end of a group"),
        ("c", "d", "during the next group's fetch"),
    ]:
        waiting, rc, out = apply_timed(root / f"timed-{expire_at}", expire_at, look_at)
        check(
            f"time up {when}: settled before the next inspection",
            waiting == [[]],
            str(waiting),
        )
        check(
            f"time up {when}: the run still clones and finishes clean",
            rc == 0 and "across 2 files" in out,
            f"{rc} {out}",
        )


class Stale:
    """A duplicate inspected before something else changes it, as a slow file
    ahead of it in the queue would allow."""

    def __init__(self, root: Path, name: str) -> None:
        self.dir = root / name
        self.dir.mkdir()
        self.canonical, self.dup = self.dir / "canonical", self.dir / "dup"
        self.canonical.write_bytes(BODY)
        self.dup.write_bytes(BODY)
        self.paths = [full(self.canonical), full(self.dup)]
        self.inspected = [engine._inspect(p) for p in self.paths]
        self.work_dir = full(self.dir / ".work")
        self.skips = engine._Skips(lambda _: None, False)
        self.swaps = engine._Swaps(
            apfs_syscalls.open_work_dir(self.work_dir),
            self.work_dir,
            False,
            self.skips,
            lambda _: None,
            lambda _: None,
        )

    def apply(self) -> None:
        engine.dedupe_group(
            self.paths, self.inspected, self.swaps, self.skips, lambda _: None
        )
        self.swaps.flush()

    def replace_dup(self) -> None:
        fresh = self.dir / "fresh"
        fresh.write_bytes(BODY)
        fresh.rename(self.dup)


def test_stale_inspections(root: Path) -> None:
    # The inspection says this file has one link. Going by that would break the
    # hard link it has now.
    s = Stale(root, "linked")
    s.replace_dup()
    os.link(s.dup, s.dir / "other-name")
    ino = s.dup.stat().st_ino
    s.apply()
    check(
        "stale: a hard link made since inspection is kept",
        s.dup.stat().st_ino == ino
        and s.skips.counts.get(engine.SkipKind.HARD_LINKED) == 1,
    )

    s = Stale(root, "gone")
    s.dup.unlink()
    s.apply()
    check(
        "stale: a file deleted since inspection is skipped",
        s.skips.total() == 1 and s.swaps.cloned == 0 and not s.dup.exists(),
    )

    # refuses goes by inode and is the only check that sees a writer whose fd is
    # closed, so the inode has to be the file's current one.
    s = Stale(root, "mapped")
    s.replace_dup()
    writer = Writer(MAP_WRITABLE, s.dup)
    s.apply()
    writer.write_and_exit()
    check(
        "stale: a file mapped under a new inode is left alone",
        s.skips.counts.get(engine.SkipKind.IN_USE) == 1 and s.swaps.cloned == 0,
        str(s.skips.counts),
    )

    s = Stale(root, "plain")
    s.apply()
    check("stale: an unchanged file still clones", s.swaps.cloned == 1)

    # The clone calls an apply makes, so a test can tell "skipped before a clone
    # was made" from "made one and then removed it".
    real_clonefileat = apfs_syscalls.clonefileat
    clone_calls: list[str] = []

    def counted_clonefileat(
        src: "engine.FullPath", dirfd: int, name: "engine.Basename"
    ) -> None:
        clone_calls.append(name)
        real_clonefileat(src, dirfd, name)

    apfs_syscalls.clonefileat = counted_clonefileat

    # Protection set after the apply's fresh look at the path, just before the
    # swap, is caught on the opened duplicate before a clone is made.
    clone_calls.clear()
    s = Stale(root, "locked-after-look")
    open_parent = apfs_syscalls.open_parent_dir

    def lock_then_open(dup: "engine.FullPath") -> int:
        os.chflags(s.dup, stat.UF_IMMUTABLE)
        return open_parent(dup)

    apfs_syscalls.open_parent_dir = lock_then_open
    try:
        s.apply()
        work = os.listdir(s.work_dir)
    finally:
        apfs_syscalls.open_parent_dir = open_parent
        os.chflags(s.dup, 0)
    check(
        "stale: a dup locked after the fresh look is skipped before a clone is made",
        s.skips.counts == {engine.SkipKind.PROTECTED: 1}
        and s.swaps.cloned == 0
        and not clone_calls
        and not work,
        f"cloned={s.swaps.cloned} skips={s.skips.counts} clones={clone_calls} work={work}",
    )

    # A deny-delete entry added after the clone is made is caught on the
    # duplicate's descriptor before its metadata (and that entry) is copied, so
    # the clone stays removable.
    s = Stale(root, "acl-after-clone")
    ino = s.dup.stat().st_ino
    clonefileat = apfs_syscalls.clonefileat

    def clone_then_protect(
        src: "engine.FullPath", dirfd: int, name: "engine.Basename"
    ) -> None:
        clonefileat(src, dirfd, name)
        subprocess.run(["chmod", "+a", "everyone deny delete", str(s.dup)], check=True)

    apfs_syscalls.clonefileat = clone_then_protect
    try:
        s.apply()
        work = os.listdir(s.work_dir)
        acl = subprocess.run(
            ["ls", "-le", str(s.dup)], check=False, capture_output=True, text=True
        ).stdout
    finally:
        apfs_syscalls.clonefileat = clonefileat
        subprocess.run(["chmod", "-N", str(s.dup)], check=False)
    check(
        "stale: a deny-delete entry added after the clone stops the swap, clone removed",
        s.skips.counts == {engine.SkipKind.PROTECTED: 1}
        and s.swaps.cloned == 0
        and not work
        and s.dup.stat().st_ino == ino
        and "deny delete" in acl,
        f"cloned={s.swaps.cloned} skips={s.skips.counts} work={work} acl={acl!r}",
    )

    # Protection set after inspection is caught by the apply's own look, before a
    # clone is made: a clone made for a protected file could not be removed.
    for name, locked in (("locked-dup", "dup"), ("locked-canonical", "canonical")):
        clone_calls.clear()
        s = Stale(root, name)
        target = s.dup if locked == "dup" else s.canonical
        os.chflags(target, stat.UF_IMMUTABLE)
        try:
            s.apply()
            work = os.listdir(s.work_dir)
        finally:
            os.chflags(target, 0)
        check(
            f"stale: a {locked} locked after inspection is skipped without a clone",
            s.skips.counts == {engine.SkipKind.PROTECTED: 1}
            and s.swaps.cloned == 0
            and not clone_calls
            and not work,
            f"cloned={s.swaps.cloned} skips={s.skips.counts} clones={clone_calls} work={work}",
        )

    # A clone this swap made that cannot be removed is reported, naming the
    # leftover, whatever the verbosity, and the original is left in place. The
    # clone is made immutable once made, and the duplicate then protected, so
    # the swap backs out and its cleanup is refused.
    s = Stale(root, "stuck-clone")
    logged = []
    s.swaps._log = logged.append
    dup_ino = s.dup.stat().st_ino
    made: list[str] = []

    def clone_then_stick(
        src: "engine.FullPath", dirfd: int, name: "engine.Basename"
    ) -> None:
        real_clonefileat(src, dirfd, name)
        made.append(name)
        os.chflags(os.path.join(s.work_dir, name), stat.UF_IMMUTABLE)
        subprocess.run(["chmod", "+a", "everyone deny delete", str(s.dup)], check=True)

    apfs_syscalls.clonefileat = clone_then_stick
    try:
        s.apply()
    finally:
        apfs_syscalls.clonefileat = counted_clonefileat
        subprocess.run(["chmod", "-N", str(s.dup)], check=False)
        for name in made:
            os.chflags(os.path.join(s.work_dir, name), 0)
    leftover = f"{s.work_dir}/{made[0]}" if made else "?"
    check(
        "stale: a clone the swap made that cannot be removed is reported",
        any(
            line.startswith("warning:")
            and "could not remove the unused clone" in line
            and leftover in line
            for line in logged
        )
        and s.dup.stat().st_ino == dup_ino,
        f"logged={logged} made={made}",
    )

    # A clone call that fails leaves the work directory as it found it: an entry
    # already under that name is not this swap's to remove, and no warning about
    # an unused clone is given for a clone that was never made.
    s = Stale(root, "clone-fails")
    logged: list[str] = []
    s.swaps._log = logged.append

    def clone_exists(
        src: "engine.FullPath", dirfd: int, name: "engine.Basename"
    ) -> None:
        with open(os.path.join(s.work_dir, name), "w") as f:
            f.write("not this swap's\n")
        raise FileExistsError(errno.EEXIST, "File exists")

    apfs_syscalls.clonefileat = clone_exists
    try:
        s.apply()
    finally:
        apfs_syscalls.clonefileat = counted_clonefileat
    work = os.listdir(s.work_dir)
    check(
        "stale: a failed clone call leaves the work directory as it was",
        len(work) == 1
        and s.swaps.cloned == 0
        and not any("unused clone" in line for line in logged),
        f"work={work} logged={logged}",
    )
    apfs_syscalls.clonefileat = real_clonefileat


def test_progress() -> None:
    def setup(swaps: Any) -> tuple[list[str], list[float], "engine._Progress"]:
        lines: list[str] = []
        now = [1000.0]
        skips = engine._Skips(lambda _: None, False)
        skips.add(engine.SkipKind.CHANGED, engine.FullPath("/x"), "")
        return (
            lines,
            now,
            engine._Progress(200, swaps, skips, lines.append, lambda: now[0]),
        )

    lines, now, progress = setup(SimpleNamespace(cloned=5))
    progress.advance(50)
    now[0] += engine.PROGRESS_SECONDS - 1
    progress.advance(1)
    check("progress: silent before the interval", lines == [], str(lines))
    now[0] += 1
    progress.advance(49)
    check(
        "progress: reports counts at the interval",
        lines
        == [
            "progress: 100 of 200 files checked (50%), 5 cloned, 1 skipped, 1m00s elapsed"
        ],
        str(lines),
    )
    now[0] += 1
    progress.advance(1)
    check("progress: not again until the next interval", len(lines) == 1, str(lines))

    lines, now, progress = setup(None)
    now[0] += engine.PROGRESS_SECONDS
    progress.advance(2)
    check(
        "progress: a dry run has no clone count", "cloned" not in lines[0], str(lines)
    )


def main() -> int:
    # Resolved because the work directory refuses a symlink in its path, and the
    # temp directory is reached through /var, which is one.
    root = Path(tempfile.mkdtemp(prefix="apfsdedupe-inspect.")).resolve()
    try:
        test_worker_count()
        test_same_answers(root)
        test_read_ahead_is_bounded()
        test_worker_failure_is_not_swallowed()
        test_threaded_run(root)
        test_stopped_runs(root)
        test_settled_while_groups_are_fetched(root)
        test_stale_inspections(root)
        test_progress()
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
