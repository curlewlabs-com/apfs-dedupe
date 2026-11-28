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
from typing import TYPE_CHECKING, NamedTuple, cast

from apfs_syscalls import libsystem

if TYPE_CHECKING:
    from apply import Basename


# libproc, from <libproc.h> and <sys/proc_info.h>, the interface lsof is built on.
# The sizes and offsets are the kernel's struct layouts, read with offsetof();
# writer_scan_works proves them at the start of every --apply, so a layout that
# changes in a future macOS refuses the run rather than disabling the protection.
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

# int proc_listallpids(void *buffer, int buffersize)                <libproc.h>
libsystem.proc_listallpids.argtypes = (ctypes.c_void_p, ctypes.c_int)
libsystem.proc_listallpids.restype = ctypes.c_int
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


_pid_buf = ctypes.create_string_buffer(4 * 65536)
_fd_buf = ctypes.create_string_buffer(_FDINFO.size * 65536)
_vnode_buf = ctypes.create_string_buffer(_VNODE_FDINFO_SIZE)
_region_buf = ctypes.create_string_buffer(_REGION_SIZE)
_name_buf = ctypes.create_string_buffer(256)


def _process_name(pid: int) -> str:
    used = libsystem.proc_name(pid, _name_buf, len(_name_buf))
    return _name_buf.value.decode(errors="replace") if used > 0 else "unknown"


def _add_writable_maps(pid: int, files: set[tuple[int, int]]) -> None:
    """Add every file pid has mapped writable. A process can close the fd and keep
    writing through the mapping, which the fd walk cannot see. Private mappings
    count too: telling them from shared ones gains little, and the only cost is
    leaving a file that is in use out of this run."""
    address = 0
    while (
        libsystem.proc_pidinfo(
            pid, PROC_PIDREGIONPATHINFO, address, _region_buf, _REGION_SIZE
        )
        == _REGION_SIZE
    ):
        if _REGION_PROT.unpack_from(_region_buf, 0)[0] & VM_PROT_WRITE:
            dev, ino = _REGION_ID.unpack_from(_region_buf, _REGION_ID_OFFSET)
            if ino:
                files.add((dev, ino))
        start, size = _REGION_SPAN.unpack_from(_region_buf, _REGION_SPAN_OFFSET)
        if start + size <= address:
            break
        address = start + size


def scan_writers(maps: bool) -> WriterScan:
    """Record the file inodes observed with write-capable fds or mappings.

    The result lists unreadable processes as blind spots. Callers account
    for writers that may arrive after the scan visits a process.
    """
    count = libsystem.proc_listallpids(_pid_buf, len(_pid_buf))
    if count <= 0:
        reason = f"could not list processes: {os.strerror(ctypes.get_errno())}"
        return WriterScan(set(), [BlindSpot(0, "the process list", reason)])
    files: set[tuple[int, int]] = set()
    blind: list[BlindSpot] = []
    for pid in struct.unpack_from(f"={count}i", _pid_buf):
        # kernel_task holds no file descriptors, and refuses a non-root caller, so
        # reporting it would flag a blind spot that is not one.
        if pid == 0:
            continue
        ctypes.set_errno(0)
        used = libsystem.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, _fd_buf, len(_fd_buf))
        if used <= 0:
            # ESRCH, or no error at all, is a process that has since exited, so it
            # holds nothing.
            error = ctypes.get_errno()
            if error not in (0, errno.ESRCH):
                blind.append(BlindSpot(pid, _process_name(pid), os.strerror(error)))
            continue
        if used >= len(_fd_buf):
            blind.append(
                BlindSpot(
                    pid, _process_name(pid), "more open files than the scan can read"
                )
            )
        for fd, kind in _FDINFO.iter_unpack(memoryview(_fd_buf)[:used]):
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
            _add_writable_maps(pid, files)
    return WriterScan(files, blind)


def writer_scan_works(work_fd: int) -> bool:
    """Prove the scan sees a real writer and a real writable mapping, using this
    process as the subject. This is the protection that stops a run from losing
    someone's data, and it fails silently if a future macOS changes the structs
    it parses, so every --apply checks it first."""
    opened = cast("Basename", ".apfsdedupe-" + secrets.token_hex(16))
    mapped = cast("Basename", ".apfsdedupe-" + secrets.token_hex(16))
    flags = os.O_CREAT | os.O_EXCL | os.O_RDWR | os.O_CLOEXEC
    open_fd = os.open(opened, flags, 0o600, dir_fd=work_fd)
    map_fd = os.open(mapped, flags, 0o600, dir_fd=work_fd)
    try:
        os.write(map_fd, b"x")
        mapping = mmap.mmap(map_fd, 1)
        try:
            os.close(map_fd)
            map_fd = -1
            st_opened = os.fstat(open_fd)
            st_mapped = os.stat(mapped, dir_fd=work_fd)
            files = scan_writers(maps=True).files
            return (st_opened.st_dev, st_opened.st_ino) in files and (
                st_mapped.st_dev,
                st_mapped.st_ino,
            ) in files
        finally:
            mapping.close()
    finally:
        os.close(open_fd)
        if map_fd >= 0:
            os.close(map_fd)
        os.unlink(opened, dir_fd=work_fd)
        os.unlink(mapped, dir_fd=work_fd)
