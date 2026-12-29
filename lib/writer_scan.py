"""Process writer identification and the self-check that gates apply mode.

The engine serializes scans and its startup probe because they use the same
native scratch buffers.
"""

import ctypes
import errno
import mmap
import os
import secrets
import struct
from collections.abc import Callable
from contextlib import ExitStack
from typing import TYPE_CHECKING, NamedTuple, cast

from apfs_syscalls import libsystem

if TYPE_CHECKING:
    from apply import Basename


# libproc, from <libproc.h> and <sys/proc_info.h>, the interface lsof is built on.
# The sizes and offsets are the kernel's struct layouts, read with offsetof();
# writer_scan_works proves them at the start of every --apply, so a layout that
# changes in a future macOS refuses the run rather than disabling the protection.
PROC_ALL_PIDS = 1
PROC_PIDLISTFDS = 1
PROC_PIDREGIONPATHINFO = 8
PROC_PIDFDVNODEINFO = 1
PROX_FDTYPE_VNODE = 1
# fi_openflags bit, from the kernel's <sys/fcntl.h>: the fd was opened for writing.
FWRITE = 0x0002
VM_PROT_WRITE = 0x02
_FDINFO = struct.Struct("=iI")  # struct proc_fdinfo: proc_fd, proc_fdtype
_VNODE_FDINFO_SIZE = 176  # struct vnode_fdinfo
_VNODE_FLAGS = struct.Struct("=I")  # pfi.fi_openflags, at offset 0
_VNODE_ID = struct.Struct("=I4xQ")  # pvi.vi_stat.vst_dev, vst_ino, at offset 24
_VNODE_ID_OFFSET = 24
_REGION_SIZE = 1272  # struct proc_regionwithpathinfo
_REGION_PROT = struct.Struct("=I")  # pri_protection, at offset 0
_REGION_SPAN = struct.Struct("=QQ")  # pri_address, pri_size, at offset 80
_REGION_SPAN_OFFSET = 80
_REGION_ID = struct.Struct("=I4xQ")  # vst_dev, vst_ino, at offset 96
_REGION_ID_OFFSET = 96

# int proc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize)
libsystem.proc_listpids.argtypes = (
    ctypes.c_uint32,
    ctypes.c_uint32,
    ctypes.c_void_p,
    ctypes.c_int,
)
libsystem.proc_listpids.restype = ctypes.c_int
# int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size)
libsystem.proc_pidinfo.argtypes = (
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_uint64,
    ctypes.c_void_p,
    ctypes.c_int,
)
libsystem.proc_pidinfo.restype = ctypes.c_int
# int proc_pidfdinfo(int pid, int fd, int flavor, void *buf, int size)
libsystem.proc_pidfdinfo.argtypes = (
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_int,
)
libsystem.proc_pidfdinfo.restype = ctypes.c_int
# int proc_name(int pid, void *buffer, uint32_t buffersize)
libsystem.proc_name.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
libsystem.proc_name.restype = ctypes.c_int
# Python's mmap keeps a duplicate fd on supported versions such as 3.12, so
# the startup probe needs the native mapping to exercise the map walk alone.
libsystem.mmap.argtypes = (
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int64,
)
libsystem.mmap.restype = ctypes.c_void_p
libsystem.munmap.argtypes = (ctypes.c_void_p, ctypes.c_size_t)
libsystem.munmap.restype = ctypes.c_int
_MAP_FAILED = ctypes.c_void_p(-1).value


class BlindSpot(NamedTuple):
    """A process the scan could not read, kept as what a person needs to act on
    it: which process, and why. A pid of 0 means the process list itself failed."""

    pid: int
    name: str
    reason: str


class WriterScan(NamedTuple):
    """Every file some process could still write, and each process we could not
    inspect, which is every other user's process when not running as root."""

    files: set[tuple[int, int]]
    blind: list[BlindSpot]

    @property
    def reliable(self) -> bool:
        """Whether a file missing from `files` can be taken as written by no
        process. Not when the process list failed, which read no process, or
        when root could not read one, which should never happen. Without root,
        a process the scan could not read is accepted whoever owns it, since
        other users' processes are unreadable on every scan, and the summary
        states how many."""
        if os.geteuid() == 0:
            return not self.blind
        return all(spot.pid for spot in self.blind)


class _ListBuffer:
    """Scratch space for a libproc list. The kernel stops a list at the end of
    the buffer without saying so, so a list that fills it is read again into
    one twice the size."""

    def __init__(self, size: int) -> None:
        self.buf = ctypes.create_string_buffer(size)

    def read(self, call: Callable[..., int], *args: int) -> int:
        """call(*args, buffer, size), which returns the bytes it filled, or 0
        with errno set."""
        while True:
            ctypes.set_errno(0)
            used = call(*args, self.buf, len(self.buf))
            if used < len(self.buf):
                return used
            self.buf = ctypes.create_string_buffer(2 * len(self.buf))


_pids = _ListBuffer(4 * 4096)
_fds = _ListBuffer(_FDINFO.size * 1024)
_vnode_buf = ctypes.create_string_buffer(_VNODE_FDINFO_SIZE)
_region_buf = ctypes.create_string_buffer(_REGION_SIZE)
_name_buf = ctypes.create_string_buffer(256)


def _process_name(pid: int) -> str:
    used = libsystem.proc_name(pid, _name_buf, len(_name_buf))
    return _name_buf.value.decode(errors="replace") if used > 0 else "unknown"


def _add_writable_maps(pid: int, files: set[tuple[int, int]]) -> str | None:
    """Add every file pid has mapped writable, and say why the walk stopped
    short of the end of the map, or None. A process can close the fd and keep
    writing through the mapping, which the fd walk cannot see. Private mappings
    count too: telling them from shared ones gains little, and the only cost is
    leaving a file that is in use out of this run."""
    address = 0
    while True:
        ctypes.set_errno(0)
        if (
            libsystem.proc_pidinfo(
                pid, PROC_PIDREGIONPATHINFO, address, _region_buf, _REGION_SIZE
            )
            != _REGION_SIZE
        ):
            # EINVAL is the kernel's answer past the last region, and ESRCH a
            # process that has exited, which maps nothing.
            error = ctypes.get_errno()
            if error in (errno.EINVAL, errno.ESRCH):
                return None
            return f"cannot read its memory map: {os.strerror(error)}"
        if _REGION_PROT.unpack_from(_region_buf, 0)[0] & VM_PROT_WRITE:
            dev, ino = _REGION_ID.unpack_from(_region_buf, _REGION_ID_OFFSET)
            # No inode: anonymous memory, or a file this process may not stat,
            # which scan_writers explains is never one the run swaps.
            if ino:
                files.add((dev, ino))
        start, size = _REGION_SPAN.unpack_from(_region_buf, _REGION_SPAN_OFFSET)
        if start + size <= address:
            return "its memory map did not advance"
        address = start + size


def scan_writers(maps: bool) -> WriterScan:
    """Record the file inodes observed with write-capable fds or mappings.

    The result lists unreadable processes as blind spots. Callers account
    for writers that may arrive after the scan visits a process.
    """
    listed = _pids.read(libsystem.proc_listpids, PROC_ALL_PIDS, 0)
    if listed <= 0:
        reason = f"could not list processes: {os.strerror(ctypes.get_errno())}"
        return WriterScan(set(), [BlindSpot(0, "the process list", reason)])
    files: set[tuple[int, int]] = set()
    blind: list[BlindSpot] = []
    for pid in struct.unpack_from(f"={listed // 4}i", _pids.buf):
        # kernel_task holds no file descriptors, and refuses a non-root caller, so
        # reporting it would flag a blind spot that is not one.
        if pid == 0:
            continue
        used = _fds.read(libsystem.proc_pidinfo, pid, PROC_PIDLISTFDS, 0)
        error = ctypes.get_errno()
        # An empty list with no error is a live process with every descriptor
        # closed, which can still write through a mapping.
        if used <= 0 and error:
            # ESRCH is a process that has since exited, so it holds nothing.
            if error != errno.ESRCH:
                blind.append(BlindSpot(pid, _process_name(pid), os.strerror(error)))
            continue
        # A lookup fails for a descriptor closed or reused since the list, or
        # for a file this process may not stat: the kernel stats it with this
        # process's credentials, the same check as the run's own lstat of each
        # duplicate before its swap, so the run never swaps such a file.
        for fd, kind in _FDINFO.iter_unpack(memoryview(_fds.buf)[:used]):
            if (
                kind == PROX_FDTYPE_VNODE
                and libsystem.proc_pidfdinfo(
                    pid, fd, PROC_PIDFDVNODEINFO, _vnode_buf, _VNODE_FDINFO_SIZE
                )
                == _VNODE_FDINFO_SIZE
                and _VNODE_FLAGS.unpack_from(_vnode_buf, 0)[0] & FWRITE
            ):
                files.add(_VNODE_ID.unpack_from(_vnode_buf, _VNODE_ID_OFFSET))
        if maps:
            unread = _add_writable_maps(pid, files)
            if unread is not None:
                blind.append(BlindSpot(pid, _process_name(pid), unread))
    return WriterScan(files, blind)


def _unmap_probe(address: int | None, length: int) -> None:
    if libsystem.munmap(address, length) != 0:
        error = ctypes.get_errno()
        raise OSError(error, f"cannot unmap the writer probe: {os.strerror(error)}")


def writer_scan_works(work_fd: int) -> bool:
    """Prove the scan sees a real writer and a real writable mapping, using this
    process as the subject. This is the protection that stops a run from losing
    someone's data, and it fails silently if a future macOS changes the structs
    it parses, so every --apply checks it first."""
    opened = cast("Basename", ".apfsdedupe-" + secrets.token_hex(16))
    mapped = cast("Basename", ".apfsdedupe-" + secrets.token_hex(16))
    flags = os.O_CREAT | os.O_EXCL | os.O_RDWR | os.O_CLOEXEC
    with ExitStack() as cleanup:
        open_fd = os.open(opened, flags, 0o600, dir_fd=work_fd)
        cleanup.callback(os.unlink, opened, dir_fd=work_fd)
        cleanup.callback(os.close, open_fd)
        map_fd = os.open(mapped, flags, 0o600, dir_fd=work_fd)
        cleanup.callback(os.unlink, mapped, dir_fd=work_fd)
        try:
            length = os.write(map_fd, b"x")
            st_mapped = os.fstat(map_fd)
            address: int | None = libsystem.mmap(
                None,
                length,
                mmap.PROT_READ | mmap.PROT_WRITE,
                mmap.MAP_SHARED,
                map_fd,
                0,
            )
            if address == _MAP_FAILED:
                error = ctypes.get_errno()
                raise OSError(
                    error, f"cannot map the writer probe: {os.strerror(error)}"
                )
            cleanup.callback(_unmap_probe, address, length)
        finally:
            os.close(map_fd)

        st_opened = os.fstat(open_fd)
        opened_id = (st_opened.st_dev, st_opened.st_ino)
        mapped_id = (st_mapped.st_dev, st_mapped.st_ino)
        fd_files = scan_writers(maps=False).files
        return (
            opened_id in fd_files
            and mapped_id not in fd_files
            and mapped_id in scan_writers(maps=True).files
        )
