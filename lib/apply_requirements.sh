# shellcheck shell=sh
# The macOS prerequisite shared by direct and scheduled apply.

macos_supports_apply() {
    # Earlier kernels silently ignore CLONE_NOFOLLOW_ANY. Without it, apply
    # cannot guarantee that the clone source is reached without symlinks.
    case "${1%%.*}" in
        "" | *[!0-9]*) return 1 ;;
        *) [ "${1%%.*}" -ge 15 ] ;;
    esac
}

require_apply_macos() {
    # The scanner's PATH can include package directories. The apply floor
    # must be decided by the operating system's own version utility.
    apply_os_version=$(/usr/bin/sw_vers -productVersion 2>/dev/null) || apply_os_version=unknown
    macos_supports_apply "$apply_os_version" && return 0
    echo "error: --apply requires macOS 15+ for symlink-safe cloning (this is macOS $apply_os_version)." >&2
    return 1
}
