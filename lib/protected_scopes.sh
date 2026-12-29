# shellcheck shell=sh
# Protected scan roots, shared by the wrapper and scheduled job preflight.

protected_scope_ids() {
    # Match by identity because a case-insensitive volume can retain the case
    # used to spell its path. All supported Macs have these roots, so fail if
    # any cannot be identified.
    for _protected_root in / /System /System/Volumes/Data; do
        _protected_id=$(/usr/bin/stat -f '%d:%i' "$_protected_root") || {
            printf 'error: cannot stat %s to keep it out of the scan%s.\n' "$_protected_root" "$1" >&2
            return 1
        }
        printf ' %s' "$_protected_id"
    done
}

require_unprotected_scope() {
    case " $PROTECTED_IDS " in
        *" $1 "*)
            printf "error: refusing to dedupe '%s' -- that sweeps system/Apple areas.\n       %s\n" "$2" "$3" >&2
            return 1
            ;;
    esac
}
