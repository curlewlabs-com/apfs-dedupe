# shellcheck shell=sh
# Whether the compiled engine can be run, for apfs-dedupe.sh and
# install-daily.sh, which source this file.

# require_engine DIR: set ENGINE to DIR/lib/apfs-dedupe-engine, or say in one
# line why it cannot be run and return 1. In a checkout, with src/ beside the
# scripts, an engine older than the Makefile or any file under src/ is refused:
# after a pull it is a build of other source than the scripts beside it expect.
# A copy without src/ has no source to compare with and is not checked.
require_engine() {
    ENGINE="$1/lib/apfs-dedupe-engine"
    if [ ! -x "$ENGINE" ]; then
        echo "error: the engine is not built ($ENGINE is missing); run make in $1." >&2
        return 1
    fi
    [ -d "$1/src" ] || return 0
    # /usr/bin/find: the scanner's PATH can hold another find.
    if ! _newer=$(/usr/bin/find "$1/Makefile" "$1/src" -newer "$ENGINE"); then
        echo "error: cannot compare $ENGINE with its source in $1." >&2
        return 1
    fi
    if [ -n "$_newer" ]; then
        echo "error: the engine is older than its source ($ENGINE); run make in $1." >&2
        return 1
    fi
}
