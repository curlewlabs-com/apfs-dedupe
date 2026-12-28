"""Check that the CLI's scope supports APFS cloning."""

import ctypes
import os
import sys


class _StatFS(ctypes.Structure):
    # The 64-bit inode layout from macOS <sys/mount.h> lets us read the mount's
    # type directly, including for paths that are below the mount point.
    f_fstypename: bytes
    _fields_ = [
        ("f_bsize", ctypes.c_uint32),
        ("f_iosize", ctypes.c_int32),
        ("f_blocks", ctypes.c_uint64),
        ("f_bfree", ctypes.c_uint64),
        ("f_bavail", ctypes.c_uint64),
        ("f_files", ctypes.c_uint64),
        ("f_ffree", ctypes.c_uint64),
        ("f_fsid", ctypes.c_int32 * 2),
        ("f_owner", ctypes.c_uint32),
        ("f_type", ctypes.c_uint32),
        ("f_flags", ctypes.c_uint32),
        ("f_fssubtype", ctypes.c_uint32),
        ("f_fstypename", ctypes.c_char * 16),
        ("f_mntonname", ctypes.c_char * 1024),
        ("f_mntfromname", ctypes.c_char * 1024),
        ("f_flags_ext", ctypes.c_uint32),
        ("f_reserved", ctypes.c_uint32 * 7),
    ]


def _filesystem_type(scope: str) -> str:
    libc = ctypes.CDLL(None, use_errno=True)
    # On Intel the inode64 ABI is a separate symbol. Apple silicon uses it
    # for the unadorned name as well.
    statfs = getattr(libc, "statfs$INODE64", libc.statfs)
    statfs.argtypes = (ctypes.c_char_p, ctypes.POINTER(_StatFS))
    statfs.restype = ctypes.c_int
    info = _StatFS()
    if statfs(os.fsencode(scope), ctypes.byref(info)) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    return (info.f_fstypename or b"unknown").decode("ascii", errors="backslashreplace")


def _require_apfs(scope: str) -> int:
    try:
        filesystem = _filesystem_type(scope)
    except OSError as error:
        print(
            f"error: cannot determine filesystem for scope {scope!r}: {error}",
            file=sys.stderr,
        )
        return 1
    if filesystem != "apfs":
        print(
            f"error: scope {scope!r} uses {filesystem}. An APFS volume is required.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(_require_apfs(sys.argv[1]))
