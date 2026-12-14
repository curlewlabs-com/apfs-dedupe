# shellcheck shell=sh
# Whether a directory is fclones' hash cache or inside it, for apfs-dedupe.sh
# and install-daily.sh, which source this file to refuse such a first scope.
#
# The first scope holds an apply's work directory, where an interrupted run can
# leave displaced originals, and the cache is cleared by deleting its directory,
# so a first scope there could lose them.

# PATH with a slash after it, ASCII letters lowered. LC_ALL=C makes tr work on
# bytes: in the caller's locale it decodes, and a path that is not valid there
# would fail or be cut short.
fold_path() {
    printf '%s/' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'
}

# in_fclones_cache REAL_PATH: true if REAL_PATH (already resolved, as pwd -P
# gives it) is at or under a fclones cache. That is any account's
# Library/Caches/fclones by its path, and, through whatever links lead there,
# the cache of $HOME, of the running account and of root, which are the homes a
# manual, sudo or scheduled run takes its cache from. Case is ignored, since a
# case-insensitive volume keeps the case that was typed. Anything that cannot be
# worked out counts as inside, so the refusal fails closed.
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
    for _home in "${HOME:-}" "$_account_home" "$_root_home"; do
        case "$_home" in
            /*) ;;
            *) continue ;;
        esac
        _caches=$(
            unset CDPATH
            cd -- "$_home/Library/Caches" 2>/dev/null && pwd -P
        ) || continue
        _cache=$(fold_path "$_caches/fclones") || return 0
        case "$_scope" in
            "$_cache"*) return 0 ;;
        esac
    done
    return 1
}
