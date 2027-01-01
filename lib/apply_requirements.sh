# shellcheck shell=sh
# The macOS prerequisite shared by direct and scheduled runs: the engine is
# built for macOS 15 (MACOSX_DEPLOYMENT_TARGET in the Makefile) and does not
# load on an older one.

macos_supports_apply() {
    # macOS 15 is the oldest release the tool is built and tested on, and a
    # version that cannot be read is refused with the older ones.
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
    echo "error: apfs-dedupe requires macOS 15+, the oldest release it is built and tested on (this is macOS $apply_os_version)." >&2
    return 1
}
