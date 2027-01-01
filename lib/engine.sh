# shellcheck shell=sh
# Whether the compiled engine can be run, for apfs-dedupe.sh and
# install-daily.sh, which source this file.

# require_engine DIR: set ENGINE to DIR/lib/apfs-dedupe-engine, building it
# first in a checkout where it needs it, or say why it cannot be run and
# return 1. In a checkout, with src/ beside the scripts, an engine that is
# missing, or older than any of its build's inputs (the Makefile and the .c
# and .h files under src/), is built with the checkout's make: after a clone
# or a pull the engine is not a build of the source beside it. Nothing else
# counts, so a Finder .DS_Store or an editor's backup file made under src/
# after the build does not start one. Without Apple's Command Line Tools,
# which make and clang come from, it asks macOS to install them and says to
# run again once they are. A copy without src/ has no source to build or
# compare with, and its engine is only checked for.
require_engine() {
    ENGINE="$1/lib/apfs-dedupe-engine"
    if [ ! -d "$1/src" ]; then
        [ -x "$ENGINE" ] && return 0
        echo "error: the engine ($ENGINE) is missing from this installed copy; install apfs-dedupe again." >&2
        return 1
    fi
    if [ -x "$ENGINE" ]; then
        # /usr/bin/find: the scanner's PATH can hold another find.
        if ! _newer=$(/usr/bin/find "$1/Makefile" "$1/src" -type f \( -name Makefile -o -name '*.[ch]' \) \
            -newer "$ENGINE"); then
            echo "error: cannot compare $ENGINE with its source in $1." >&2
            return 1
        fi
        [ -n "$_newer" ] || return 0
    fi
    # xcode-select -p fails when there is no developer directory, which is
    # when /usr/bin/make and /usr/bin/clang have no tools to run.
    if ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
        echo "note: building the engine needs Apple's Command Line Tools; asking macOS to install them." >&2
        /usr/bin/xcode-select --install >&2 || true
        echo "error: once the Command Line Tools are installed (xcode-select --install), run this again." >&2
        return 1
    fi
    echo "note: building the engine in $1 (make)." >&2
    if ! /usr/bin/make -s -C "$1" all >&2; then
        echo "error: the engine could not be built (above); fix that, or run make in $1 to see it again." >&2
        return 1
    fi
}
