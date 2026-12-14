# shellcheck shell=sh
# Whether a directory is fclones' hash cache or inside it, for apfs-dedupe.sh
# and install-daily.sh, which source this file to refuse such a first scope.
#
# The first scope holds an apply's work directory, where an interrupted run can
# leave displaced originals, and a cache is a directory people clear by deleting
# it, so a first scope there could lose them.

# PATH with a slash after it, ASCII letters lowered. LC_ALL=C makes tr work on
# bytes: in the caller's locale it decodes, and a path that is not valid there
# would fail or be cut short.
fold_path() {
    printf '%s/' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'
}

# in_fclones_cache REAL_PATH: true if REAL_PATH (already resolved, as pwd -P
# gives it) is at or under a fclones cache. By path, that is any account's
# Library/Caches/fclones, case ignored, since a case-insensitive volume keeps the
# case that was typed. By identity, it is the cache of $HOME (relative or not, as
# lib/cache_lock.py finds it), of the running account and of root, which are
# the caches a manual, sudo or scheduled run uses: REAL_PATH or a directory above
# it has the device and inode of one, wherever links or firmlinks put it. A
# cache this account cannot see (none yet, or under a home it cannot enter) is
# not compared; a scope, or a directory above it, that cannot be examined counts
# as inside.
in_fclones_cache() {
    _scope=$(fold_path "$1") || return 0
    case "$_scope" in
        */library/caches/fclones/*) return 0 ;;
    esac
    _user=$(id -un 2>/dev/null) || _user=""
    _account_home=""
    case "$_user" in
        '' | *[!A-Za-z0-9._-]*) ;;
        *) eval "_account_home=~$_user" ;;
    esac
    _root_home=~root
    _cache_ids=" "
    for _home in "${HOME:-}" "$_account_home" "$_root_home"; do
        [ -n "$_home" ] || continue
        # -L: the cache is wherever its path leads, a link on fclones included.
        # --: a relative HOME can start with a dash.
        _id=$(/usr/bin/stat -L -f '%d:%i' -- "$_home/Library/Caches/fclones" 2>/dev/null) || continue
        _cache_ids="$_cache_ids$_id "
    done
    [ "$_cache_ids" != " " ] || return 1
    _dir=$1
    while :; do
        _id=$(/usr/bin/stat -f '%d:%i' -- "$_dir" 2>/dev/null) || return 0
        case "$_cache_ids" in
            *" $_id "*) return 0 ;;
        esac
        case "$_dir" in
            / | '') return 1 ;;
        esac
        _dir=${_dir%/*}
        [ -n "$_dir" ] || _dir=/
    done
}
