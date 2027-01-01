# shellcheck shell=sh
# Sourced by the tests that need an APFS-compressed file: where to find one.
# Neither the walk nor the inspection can make a compressed file, and no
# command here compresses one in place, so a test clones or copies one of
# these.

# compressed FILE: UF_COMPRESSED, 0x20 in <sys/stat.h>, is set on it.
compressed() { [ $(($(stat -f %f "$1") & 32)) -ne 0 ]; }

# compressed_file DIR [CHECK...]: writes the path of a compressed file on
# DIR's volume that the command CHECK, given the path as its last argument,
# accepts (any, with no CHECK), and fails if it finds none. The first tried is
# DIR/compressed-text, a compressed copy of generated text, where ditto makes
# one: --noclone, since ditto otherwise clones the copy and a clone of a plain
# file is plain, and without it for a ditto that refuses the option. Only if
# that is not made or not accepted is each application's first compressed
# file on that volume tried, as installers compress them, stopping at the
# first accepted: walking the applications takes minutes where a Mac holds
# several Xcodes.
compressed_file() {
    _dir=$1
    shift
    awk 'BEGIN { for (i = 0; i < 50000; i++) printf "compress me " }' >"$_dir/text"
    if { ditto --noclone --hfsCompression "$_dir/text" "$_dir/compressed-text" 2>/dev/null \
        || ditto --hfsCompression "$_dir/text" "$_dir/compressed-text"; } \
        && compressed "$_dir/compressed-text" && { [ $# -eq 0 ] || "$@" "$_dir/compressed-text"; }; then
        echo "$_dir/compressed-text"
        return 0
    fi
    for _app in /Applications/*.app; do
        _found=$(find "$_app" -type f -flags +compressed -size +64k 2>/dev/null | head -n 1)
        if [ -n "$_found" ] && [ "$(stat -f %d "$_found")" = "$(stat -f %d "$_dir")" ] \
            && { [ $# -eq 0 ] || "$@" "$_found"; }; then
            echo "$_found"
            return 0
        fi
    done
    return 1
}
