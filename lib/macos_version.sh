# shellcheck shell=sh
# The macOS version a run, direct or scheduled, and an install require,
# checked before either runs the engine, since the engine makes no check of
# its own. 15 is the release the Makefile builds for (MACOSX_DEPLOYMENT_TARGET).

macos_supported() {
    # macOS 15 is the oldest release the tool is built and tested on, and a
    # version that cannot be read is refused with the older ones.
    case "${1%%.*}" in
        "" | *[!0-9]*) return 1 ;;
        *) [ "${1%%.*}" -ge 15 ] ;;
    esac
}

require_macos() {
    # The scanner's PATH can include package directories. The version must be
    # read with the operating system's own version utility.
    macos_version=$(/usr/bin/sw_vers -productVersion 2>/dev/null) || macos_version=unknown
    macos_supported "$macos_version" && return 0
    echo "error: apfs-dedupe requires macOS 15+, the oldest release it is built and tested on (this is macOS $macos_version)." >&2
    return 1
}
