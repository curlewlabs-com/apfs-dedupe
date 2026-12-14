"""Native macOS bindings used by the apply, including fd-relative file access."""

from __future__ import annotations

import contextlib
import ctypes
import ctypes.util
import errno
import os
import stat
from collections.abc import Generator
from typing import TYPE_CHECKING, NoReturn

if TYPE_CHECKING:
    from apply import Basename, FullPath


# copyfile(3) flags, from <copyfile.h>:
#   COPYFILE_ACL(1) | COPYFILE_STAT(2) | COPYFILE_XATTR(4) == METADATA, no DATA.
# This is the one call that carries ACLs across, which is the gap in fclones.
COPYFILE_METADATA = 0x0007
# clonefile(2) flag (macOS 15+), from <sys/clonefile.h>: fail with ELOOP if *any*
# component of the source or destination path is a symlink -- the final component
# included (verified: CLONE_NOFOLLOW_ANY refuses a symlinked source, whereas the
# weaker CLONE_NOFOLLOW would clone the link itself). This keeps a local user who
# owns an ancestor of the clone source -- or the canonical itself -- from racing
# in a symlink to redirect the read onto an arbitrary same-volume file; it is the
# clone-side analog of O_NOFOLLOW_ANY. Firmlinks such as /Users still resolve.
# It first appears in macOS 15 (Apple's <sys/clonefile.h> through macOS 14 defines
# only CLONE_NOFOLLOW/NOOWNERCOPY/ACL), so 15 is the apply's floor -- the binding
# one, since O_NOFOLLOW_ANY is older (macOS 11). See the version check in apply.py.
CLONE_NOFOLLOW_ANY = 0x0008
# "Resolve relative paths against the current working directory" sentinel for
# the *at syscalls, used for the clone's absolute-path source. <fcntl.h>
AT_FDCWD = -2
# open(2) flag (macOS 11+), from <fcntl.h>: fail with ELOOP if *any*
# component of the path is a symlink -- the equivalent of Linux openat2's
# RESOLVE_NO_SYMLINKS. O_NOFOLLOW only guards the final component. Firmlinks
# (e.g. /Users) are not symlinks and still resolve, so the default scope works.
O_NOFOLLOW_ANY = 0x20000000
# renameatx_np(2) flag, from <sys/stdio.h>: exchange the two names atomically.
# Unlike a plain rename it keeps the displaced file, which is what lets a swap be
# verified and undone.
RENAME_SWAP = 0x00000002
# File flags that forbid replacing or deleting a file. <sys/stat.h>
LOCKED_FLAGS = (
    stat.UF_IMMUTABLE
    | stat.UF_APPEND
    | stat.SF_IMMUTABLE
    | stat.SF_APPEND
    | stat.SF_NOUNLINK
)
# From <sys/acl.h>: the extended ACL type, the entry iteration ids, the deny tag,
# and the delete permission.
ACL_TYPE_EXTENDED = 0x00000100
ACL_FIRST_ENTRY = 0
ACL_NEXT_ENTRY = -1
ACL_EXTENDED_DENY = 2
ACL_DELETE = 1 << 4

libsystem = ctypes.CDLL(ctypes.util.find_library("System"), use_errno=True)
# int clonefileat(int src_dirfd, const char *src, int dst_dirfd,
#                 const char *dst, uint32_t flags)              <sys/clonefile.h>
libsystem.clonefileat.argtypes = (
    ctypes.c_int,
    ctypes.c_char_p,
    ctypes.c_int,
    ctypes.c_char_p,
    ctypes.c_uint32,
)
libsystem.clonefileat.restype = ctypes.c_int
# int fcopyfile(int from_fd, int to_fd, copyfile_state_t, copyfile_flags_t)
libsystem.fcopyfile.argtypes = (
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_void_p,
    ctypes.c_uint32,
)
libsystem.fcopyfile.restype = ctypes.c_int
# int renameatx_np(int fromfd, const char *from, int tofd, const char *to,
#                  unsigned int flags)                              <stdio.h>
libsystem.renameatx_np.argtypes = (
    ctypes.c_int,
    ctypes.c_char_p,
    ctypes.c_int,
    ctypes.c_char_p,
    ctypes.c_uint,
)
libsystem.renameatx_np.restype = ctypes.c_int
# int sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp,
#                  size_t newlen)                                   <sys/sysctl.h>
libsystem.sysctlbyname.argtypes = (
    ctypes.c_char_p,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_size_t),
    ctypes.c_void_p,
    ctypes.c_size_t,
)
libsystem.sysctlbyname.restype = ctypes.c_int
# acl_t acl_get_link_np(const char *path, acl_type_t);
# int acl_get_entry(acl_t, int entry_id, acl_entry_t *);
# int acl_get_tag_type(acl_entry_t, acl_tag_t *);
# int acl_get_permset(acl_entry_t, acl_permset_t *);
# int acl_get_perm_np(acl_permset_t, acl_perm_t); int acl_free(void *)   <sys/acl.h>
libsystem.acl_get_link_np.argtypes = (ctypes.c_char_p, ctypes.c_int)
libsystem.acl_get_link_np.restype = ctypes.c_void_p
# acl_t acl_get_fd_np(int fd, acl_type_t)                           <sys/acl.h>
libsystem.acl_get_fd_np.argtypes = (ctypes.c_int, ctypes.c_int)
libsystem.acl_get_fd_np.restype = ctypes.c_void_p
libsystem.acl_get_entry.argtypes = (
    ctypes.c_void_p,
    ctypes.c_int,
    ctypes.POINTER(ctypes.c_void_p),
)
libsystem.acl_get_entry.restype = ctypes.c_int
libsystem.acl_get_tag_type.argtypes = (ctypes.c_void_p, ctypes.POINTER(ctypes.c_int))
libsystem.acl_get_tag_type.restype = ctypes.c_int
libsystem.acl_get_permset.argtypes = (
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_void_p),
)
libsystem.acl_get_permset.restype = ctypes.c_int
libsystem.acl_get_perm_np.argtypes = (ctypes.c_void_p, ctypes.c_int)
libsystem.acl_get_perm_np.restype = ctypes.c_int
libsystem.acl_free.argtypes = (ctypes.c_void_p,)
libsystem.acl_free.restype = ctypes.c_int


def _raise_errno() -> NoReturn:
    e = ctypes.get_errno()
    raise OSError(e, os.strerror(e))


def clonefileat(src_abs: FullPath, dst_dirfd: int, dst_name: Basename) -> None:
    """Clone src_abs into dst_name relative to dst_dirfd. The destination
    resolves against the dir fd, not a path, so a swapped parent component
    cannot redirect where the clone lands; CLONE_NOFOLLOW_ANY refuses a symlink
    anywhere in the source path (or as the destination), so the source cannot be
    redirected either."""
    if (
        libsystem.clonefileat(
            AT_FDCWD,
            os.fsencode(src_abs),
            dst_dirfd,
            os.fsencode(dst_name),
            CLONE_NOFOLLOW_ANY,
        )
        != 0
    ):
        _raise_errno()


def copy_metadata(src_fd: int, dst_fd: int) -> None:
    """Replicate src_fd's mode/owner/times/xattrs/ACLs onto dst_fd -- not its
    data. Operating on open fds means no path is re-resolved mid-apply."""
    if libsystem.fcopyfile(src_fd, dst_fd, None, COPYFILE_METADATA) != 0:
        _raise_errno()


def denies_delete(path: FullPath) -> bool:
    """Whether path's own ACL has an entry denying delete, whoever it names. Such
    a file cannot be swapped by anyone the entry covers, and working out who that
    is would mean resolving group membership, so any such entry counts. Reads the
    ACL without following a final symlink."""
    return _denies_delete(
        libsystem.acl_get_link_np(os.fsencode(path), ACL_TYPE_EXTENDED)
    )


def denies_delete_fd(fd: int) -> bool:
    """denies_delete for the file open on fd."""
    return _denies_delete(libsystem.acl_get_fd_np(fd, ACL_TYPE_EXTENDED))


def _denies_delete(acl: int | None) -> bool:
    if not acl:
        e = ctypes.get_errno()
        if e == errno.ENOENT:
            return False  # no extended ACL at all
        raise OSError(e, os.strerror(e))
    try:
        entry = ctypes.c_void_p()
        which = ACL_FIRST_ENTRY
        while libsystem.acl_get_entry(acl, which, ctypes.byref(entry)) == 0:
            which = ACL_NEXT_ENTRY
            tag = ctypes.c_int()
            permset = ctypes.c_void_p()
            if (
                libsystem.acl_get_tag_type(entry, ctypes.byref(tag)) == 0
                and tag.value == ACL_EXTENDED_DENY
                and libsystem.acl_get_permset(entry, ctypes.byref(permset)) == 0
                and libsystem.acl_get_perm_np(permset, ACL_DELETE) == 1
            ):
                return True
        return False
    finally:
        libsystem.acl_free(acl)


def swap(
    from_dirfd: int, from_name: Basename, to_dirfd: int, to_name: Basename
) -> None:
    """Exchange two names atomically. Both resolve against dir fds, for the same
    reason every other step does."""
    if (
        libsystem.renameatx_np(
            from_dirfd,
            os.fsencode(from_name),
            to_dirfd,
            os.fsencode(to_name),
            RENAME_SWAP,
        )
        != 0
    ):
        _raise_errno()


@contextlib.contextmanager
def open_fd(name: Basename, flags: int, dirfd: int) -> Generator[int, None, None]:
    """Open name relative to dirfd, never following a final-component symlink."""
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=dirfd)
    try:
        yield fd
    finally:
        os.close(fd)


def open_work_dir(path: FullPath) -> int:
    """Create and open the private directory that holds clones before a swap and
    displaced files after one. Temps live here rather than beside the duplicate
    so that tools watching the tree never see one: a displaced file waits a
    while, and `git status` reading it as untracked would fail a clean checkout.
    It must be ours and closed to everyone else, because a root run moves other
    users' files through it."""
    with contextlib.suppress(FileExistsError):
        os.mkdir(path, 0o700)
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | O_NOFOLLOW_ANY | os.O_CLOEXEC)
    st = os.fstat(fd)
    if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) & 0o077:
        os.close(fd)
        raise PermissionError(
            errno.EPERM, "work directory is not private to this user", path
        )
    return fd


def open_parent_dir(dup: FullPath) -> int:
    """Open dup's parent directory as a fd, refusing to traverse a symlink in
    *any* path component (O_NOFOLLOW_ANY, not just the final one). This is what
    makes the fd-anchored apply safe end to end: an attacker who owns an
    ancestor of dup cannot swap an intermediate component for a symlink to hand
    us a descriptor for a directory we never intended to touch."""
    parent = os.path.dirname(dup) or "."
    return os.open(parent, os.O_RDONLY | os.O_DIRECTORY | O_NOFOLLOW_ANY | os.O_CLOEXEC)


def sysctl_int(name: str) -> int | None:
    """The named 32-bit sysctl, or None if this Mac does not have it."""
    value = ctypes.c_int32()
    size = ctypes.c_size_t(ctypes.sizeof(value))
    if (
        libsystem.sysctlbyname(
            name.encode(), ctypes.byref(value), ctypes.byref(size), None, 0
        )
        != 0
    ):
        return None
    return value.value
