# shellcheck shell=sh
# Sourced by the tests that need an APFS-compressed file: where to find one.
# Neither the walk nor the inspection can make a compressed file, and no
# command here compresses one in place, so a test clones or copies one of
# these.

# compressed FILE: UF_COMPRESSED, 0x20 in <sys/stat.h>, is set on it.
compressed() { [ $(($(stat -f %f "$1") & 32)) -ne 0 ]; }

# compressed_files DIR: compressed files on DIR's volume, one per line. The
# first is DIR/compressed-text, a compressed copy of generated text, where
# ditto makes one: --noclone, since ditto otherwise clones the copy and a
# clone of a plain file is plain, and without it for a ditto that refuses
# the option. Then each application's first compressed file on that volume,
# as installers compress them, for a Mac where ditto does not compress.
compressed_files() {
    awk 'BEGIN { for (i = 0; i < 50000; i++) printf "compress me " }' >"$1/text"
    if { ditto --noclone --hfsCompression "$1/text" "$1/compressed-text" 2>/dev/null \
        || ditto --hfsCompression "$1/text" "$1/compressed-text"; } \
        && compressed "$1/compressed-text"; then
        echo "$1/compressed-text"
    fi
    for _app in /Applications/*.app; do
        _found=$(find "$_app" -type f -flags +compressed -size +64k 2>/dev/null | head -n 1)
        if [ -n "$_found" ] && [ "$(stat -f %d "$_found")" = "$(stat -f %d "$1")" ]; then
            echo "$_found"
        fi
    done
}
