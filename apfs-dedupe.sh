#!/bin/sh
# apfs-dedupe -- reclaim disk by turning duplicate files into APFS clones.
#
# Duplicate detection is delegated to fclones (fast, parallel, battle-tested).
# The apply is ours and runs windowless, crash-safe, and metadata-complete
# (including ACLs); see lib/apply.py and docs/architecture.md.
#
#   sudo ./apfs-dedupe.sh                  # dry-run over /Users
#   sudo ./apfs-dedupe.sh --apply          # actually reclaim
#   ./apfs-dedupe.sh --scope ~/projects    # narrower scope, no sudo
#   ./apfs-dedupe.sh --scope ~/a --scope ~/b  # multiple scopes (same volume)
#
# The default scope is all of /Users. Deduping across users is safe: each file
# keeps its own owner/mode/ACL and only storage is shared -- see README.md.
set -eu

SCOPE_COUNT=0
MIN="1M"
MIN_SET=""
APPLY=""
ALLOW_ROOT=""
INCLUDE_CLOUD=""
INCLUDE_APP_DATA=""
GIT_PRESET=""
VERBOSE=""
REQUIRE_AC=""
CACHE=1
PREFILTER=1

usage() {
    cat <<'EOF'
apfs-dedupe -- APFS clone deduplication for macOS.

Usage: apfs-dedupe.sh [options]

  --apply          actually clone duplicates (default: dry-run, changes no file
                   it scans; see --no-cache for fclones' hash cache)
  --scope PATH     directory to scan (default: /Users); repeatable to dedupe
                   across multiple directories on the same APFS volume
  --min SIZE       ignore files smaller than SIZE (default: 1M). A bare number
                   is BYTES (--min 100000 = ~98 KiB); add a suffix for units:
                   500K, 1M, 2G (decimal) or KiB/MiB/GiB (binary). The default
                   bounds work, not savings: cloning any ordinary allocated
                   duplicate frees at least one 4 KiB block whatever its size;
                   sparse or compressed files can occupy fewer blocks, which is
                   why output separates allocated and logical bytes. 1M just
                   trims the long tail of tiny files for the common case.
  --git            preset for git-/CI-heavy machines: set --min to 1 so the many
                   small content-addressed files (git objects, build caches)
                   where savings actually concentrate there are deduped too.
                   Scans and clones far more files; an explicit --min overrides it.
  --exclude GLOB   skip paths whose name matches GLOB, e.g. --exclude '*.iso'
                   (passed to fclones; quote it so the shell doesn't expand it);
                   repeatable
  --allow-root     permit scanning / or the data-volume root (refused by
                   default so the tool stays aimed at /Users)
  --include-cloud  also scan cloud-backed roots (iCloud Drive, File Providers,
                   Photos libraries) that are excluded by default. WARNING:
                   reading an evicted (dataless) file re-downloads it from the
                   cloud, so a broad scan can pull down gigabytes -- leave this
                   off unless those roots are fully downloaded locally.
  --include-app-data
                   also scan the protected, machine-managed ~/Library data
                   excluded by default: app-private stores (Mail, Messages,
                   Safari, sandbox Containers) plus OS-managed data (Spotlight
                   index, on-device intelligence, daemon containers) -- all
                   TCC-protected and poor dedup targets. Does not grant access:
                   only Full Disk Access does, which a scheduled daemon cannot
                   get, so reaching Desktop/Documents/Downloads means running
                   interactively from a terminal that has it.
  --verbose        print a line per cloned file (in --apply) and per skipped file;
                   default: an --apply run prints just the summary and skips are
                   summarized by reason (a dry-run always prints its full plan)
  --no-cache       do not use fclones' hash cache. By default fclones keeps the
                   hashes it computes in its cache (~/Library/Caches/fclones, or
                   /var/root/Library/Caches/fclones for root), keyed by device,
                   inode, size and modification time, so an unchanged file is
                   not read again on the next run. fclones never prunes it; past
                   4 GiB a run removes fclones' own files there and says so, and
                   that run hashes from scratch.
                   A run whose hashing step finds another run holding the cache
                   stops there: a note on stderr, no plan or summary, status 0.
  --no-prefilter   hash every file. By default the scope is listed first and
                   files that already share all their storage with an identical
                   file (APFS clones from an earlier run) are not given to
                   fclones to hash; the apply still checks each one.
                   Overlapping scopes are always hashed in full.
  --require-ac     skip the run (exit 0, changing nothing) if not on AC power. For
                   unattended/scheduled use so a laptop on battery -- e.g. during a
                   power outage -- defers this best-effort sweep to the next run on
                   AC instead of draining the battery. A desktop with no battery
                   always reads as AC, so it never skips. Off by default; a manual
                   run is never gated.
  -h, --help       show this help

Each duplicate is replaced by a copy-on-write clone of the first file in its
group: independent inode, shared storage, diverge-on-write. All metadata
(mode, owner, timestamps, xattrs, ACLs) is preserved. Files that cannot be
modified (immutable, locked by ACL, permission denied) are skipped, never
forced.

Output: the dry-run plan and the savings summary go to STDOUT; progress, and one
note for any folders that could not be read (privacy protection / permissions)
with Full Disk Access advice, go to STDERR. The summary leads with the files
scanned and how long the scan took, then the reclaim (allocated bytes first,
logical duplicate bytes in parentheses); files examined but left untouched are
summarized by reason. An --apply run prints just that summary by default -- the
per-file `cloned` lines are opt-in under --verbose, since a nightly /Users sweep
clones tens of thousands of files and one line each would bury the log. --verbose
also adds the raw fclones diagnostics and a per-file skip line on STDERR. Save
just the plan with a redirect and still watch progress on screen:
  ./apfs-dedupe.sh > plan.txt                       # dry-run plan + summary in the file
  ./apfs-dedupe.sh --apply --verbose > clones.txt    # full per-file apply record
EOF
}

# Parse options by rotating the positional parameters: each --exclude GLOB and
# --scope PATH is pushed back onto $@ as a tagged pair, so paths or globs
# containing spaces (e.g. "Application Support") stay a single argument and are
# never word-split or expanded against the cwd; every other option is consumed
# into a scalar and dropped. argc counts only the original args, so checking it
# before reading $2 stops a dangling flag from consuming a rotated argument, and
# when argc hits zero $@ holds exactly the user's --exclude and --scope pairs.
argc=$#
while [ "$argc" -gt 0 ]; do
    argc=$((argc - 1))
    case "$1" in
        --apply)
            APPLY=1
            shift
            ;;
        --allow-root)
            ALLOW_ROOT=1
            shift
            ;;
        --include-cloud)
            INCLUDE_CLOUD=1
            shift
            ;;
        --include-app-data)
            INCLUDE_APP_DATA=1
            shift
            ;;
        --git)
            GIT_PRESET=1
            shift
            ;;
        --verbose)
            VERBOSE=1
            shift
            ;;
        --require-ac)
            REQUIRE_AC=1
            shift
            ;;
        --no-cache)
            CACHE=""
            shift
            ;;
        --no-prefilter)
            PREFILTER=""
            shift
            ;;
        --min)
            [ "$argc" -gt 0 ] || {
                echo "error: --min needs a SIZE" >&2
                exit 2
            }
            MIN="${2:?--min needs a SIZE}"
            MIN_SET=1
            shift 2
            argc=$((argc - 1))
            ;;
        --min=*)
            MIN="${1#--min=}"
            MIN_SET=1
            shift
            ;;
        --scope)
            [ "$argc" -gt 0 ] || {
                echo "error: --scope needs a PATH" >&2
                exit 2
            }
            set -- "$@" --scope "$2"
            SCOPE_COUNT=$((SCOPE_COUNT + 1))
            shift 2
            argc=$((argc - 1))
            ;;
        --scope=*)
            set -- "$@" --scope "${1#--scope=}"
            SCOPE_COUNT=$((SCOPE_COUNT + 1))
            shift
            ;;
        --exclude)
            [ "$argc" -gt 0 ] || {
                echo "error: --exclude needs a GLOB" >&2
                exit 2
            }
            set -- "$@" --exclude "${2:?--exclude needs a GLOB}"
            shift 2
            argc=$((argc - 1))
            ;;
        --exclude=*)
            set -- "$@" --exclude "${1#--exclude=}"
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# --git preset: on git-/CI-heavy trees the savings concentrate in many small
# content-addressed files (git objects, build caches), and cloning any ordinary
# allocated duplicate frees at least one whole 4 KiB block regardless of logical
# size -- so there is no useful size floor for those files. Drop --min to 1
# (every non-empty file; 0-byte files save nothing and fclones --min 1 already
# excludes them), unless the user set --min explicitly, which always wins.
if [ -n "$GIT_PRESET" ] && [ -z "$MIN_SET" ]; then
    MIN=1
fi

[ "$(uname -s)" = "Darwin" ] || {
    echo "error: macOS only (uses APFS clonefile)." >&2
    exit 1
}

# Scheduled/unattended runs pass --require-ac: skip entirely when not on AC power.
# This is a best-effort "reclaim yesterday's duplicates" sweep, not critical work,
# so on a laptop running on battery -- e.g. during a power outage -- it should not
# spin the disk and drain the battery, but defer to the next run on AC. Skipped, not
# failed (exit 0): a deferred cleanup is a normal outcome, and the apply is
# idempotent, so the next AC run reclaims what this one would have. `pmset -g ps`
# prints "Now drawing from 'AC Power'" or "'Battery Power'"; a desktop with no
# battery always reads AC and so never defers. Opt-in via the flag so a manual run
# is never gated. Mirrors the AC gate on the nightly Time Machine job. Only the
# start is gated: a run already in progress when AC is lost runs to completion.
if [ -n "$REQUIRE_AC" ] && ! pmset -g ps | grep -q "AC Power"; then
    echo "apfs-dedupe: on battery power; skipping this run (--require-ac). The next scheduled run on AC will reclaim." >&2
    exit 0
fi

# Bound the scheduled-run log. When launchd runs the install-daily.sh job it
# redirects this process's stdout+stderr to one append-only log; left alone that
# log only grows. The all-users --system daemon leans on the OS's own rotator
# (newsyslog) for its root-owned log; the per-user agent cannot -- registering a
# newsyslog rule writes /etc/newsyslog.d, which needs the root the agent install
# deliberately refuses -- so the agent caps its own log here. When APFS_DEDUPE_LOGFILE
# names a file over the cap, gzip a copy aside and truncate the original in place.
# Truncating (not renaming) keeps the very inode launchd holds open, so its
# O_APPEND writes simply resume from offset zero; renaming would strand that fd on
# the archived inode, diverting the rest of this run's output there -- the live log
# would get nothing until the next launch reopens it. This is logrotate's
# "copytruncate", safe here because the scheduled job is the file's only writer and
# writes once a day. Size-gated, not age-gated, to stay deterministic (testable
# without a clock) and to avoid rotating a near-empty log on a schedule.
# Best-effort: a rotation failure warns and continues -- it must never abort the
# sweep. The --system daemon does NOT set this variable. See docs/architecture.md.
APFS_DEDUPE_LOG_MAX_BYTES=1048576 # 1 MiB
APFS_DEDUPE_LOG_KEEP=3            # compressed generations to retain
rotate_log() {
    _log=$1
    [ -f "$_log" ] || return 0
    _size=$(stat -f %z "$_log" 2>/dev/null) || return 0
    case "$_size" in '' | *[!0-9]*) return 0 ;; esac
    [ "$_size" -gt "$APFS_DEDUPE_LOG_MAX_BYTES" ] || return 0
    # Age the compressed archives outward (.(keep-1).gz -> .keep.gz drops the
    # oldest) so the archives stay bounded too, not just the live log -- otherwise
    # rotation would just move the unbounded growth into .N.gz files.
    _i=$APFS_DEDUPE_LOG_KEEP
    while [ "$_i" -gt 1 ]; do
        _prev=$((_i - 1))
        if [ -f "$_log.$_prev.gz" ]; then
            mv -f "$_log.$_prev.gz" "$_log.$_i.gz" 2>/dev/null || true
        fi
        _i=$_prev
    done
    if gzip -c "$_log" >"$_log.1.gz.tmp" 2>/dev/null && mv -f "$_log.1.gz.tmp" "$_log.1.gz" 2>/dev/null; then
        # Truncate in place -- launchd's open fd keeps appending to this inode (a
        # rename would strand it on the archive; see the header comment). Guarded
        # because a failed redirection under set -e would otherwise exit the whole
        # sweep, breaking the best-effort contract; the { ...; } 2>/dev/null wrapper
        # means a denied truncate neither aborts nor leaks a raw diagnostic into the log.
        if { : >"$_log"; } 2>/dev/null; then
            echo "apfs-dedupe: log exceeded $APFS_DEDUPE_LOG_MAX_BYTES bytes; rotated to $_log.1.gz" >&2
        else
            echo "apfs-dedupe: archived $_log but could not truncate it; continuing." >&2
        fi
    else
        rm -f "$_log.1.gz.tmp" 2>/dev/null || true
        echo "apfs-dedupe: could not rotate log $_log; continuing." >&2
    fi
}
if [ -n "${APFS_DEDUPE_LOGFILE:-}" ]; then
    rotate_log "$APFS_DEDUPE_LOGFILE"
fi

# The apply relies on CLONE_NOFOLLOW_ANY for symlink-safe path resolution, which
# Apple's <sys/clonefile.h> first defines in macOS 15; on older systems that flag
# bit is silently ignored -- degrading the safety to nothing -- so refuse apply
# mode rather than clone unsafely. (O_NOFOLLOW_ANY is older, macOS 11, but
# CLONE_NOFOLLOW_ANY is the binding floor.) Dry-run uses none of it and works on
# any macOS version (the Darwin check above still keeps this macOS-only). This is
# a fast precheck; lib/apply.py enforces the same floor itself, since it is
# independently runnable as root.
# (min of {version,15} == 15 iff version >= 15; sort -V handles 15 vs 26 and the
# legacy 10.x ordering correctly.)
if [ -n "$APPLY" ]; then
    OS_VER=$(sw_vers -productVersion 2>/dev/null || echo 0)
    if [ "$(printf '%s\n15\n' "$OS_VER" | sort -V | head -n1)" != "15" ]; then
        echo "error: --apply requires macOS 15+ for symlink-safe cloning (this is macOS $OS_VER)." >&2
        exit 1
    fi
fi

# Default to /Users when no --scope was given.
if [ "$SCOPE_COUNT" -eq 0 ]; then
    set -- "$@" --scope "/Users"
fi

# Resolve every --scope to a canonical path (this also validates existence),
# refuse whole-machine roots unless explicitly allowed, and verify all scopes
# sit on the same filesystem. /Users (the default) and any subdirectory are
# fine. The system volume is a sealed, read-only snapshot, so Apple's system
# files cannot be modified regardless; but the writable data-volume root would
# sweep /Library, /Applications, etc. -- not the point.
#
# Same-volume check: APFS clonefile and renameatx_np (into WORK_DIR) cannot
# cross volumes. Checking st_dev up front (even in dry-run) keeps the dry-run
# plan honest and guarantees every file fclones finds under --one-fs shares
# WORK_DIR's volume. /usr/bin/stat avoids GNU coreutils stat on PATH.
#
# This pass also replaces each raw scope with its canonical path (always
# starting with /) while keeping both --scope PATH and --exclude GLOB pairs
# tagged in $@, so prefilter.py can consume them directly and the fclones call
# below can either drop the scopes (with --stdin) or strip the --scope tags.
#
# Scopes are matched against the protected roots and /Users by device and inode,
# not by path text: on a case-insensitive volume `pwd -P` keeps the case that was
# typed, so /system/volumes/data is the data-volume root under another name, and
# a firmlink gives /Users a second path under /System/Volumes/Data.
PROTECTED_IDS=""
if [ -z "$ALLOW_ROOT" ]; then
    # Every supported Mac (Apple silicon, so macOS 11 or later) has all three; a
    # root that cannot be identified stops the run, so the guard never opens.
    for root in / /System /System/Volumes/Data; do
        root_id=$(/usr/bin/stat -f '%d:%i' "$root") || {
            echo "error: cannot stat $root to keep it out of the scan; pass --allow-root to skip this check." >&2
            exit 1
        }
        PROTECTED_IDS="$PROTECTED_IDS $root_id"
    done
fi
USERS_ID=$(/usr/bin/stat -f '%d:%i' /Users 2>/dev/null) || USERS_ID=""
HERE=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
# A first scope that lib/cache_scope.sh recognises as fclones' hash cache, or
# inside it, is refused; install-daily.sh refuses the same at install time.
# shellcheck source=lib/cache_scope.sh
. "$HERE/lib/cache_scope.sh"
FIRST_SCOPE=""
FIRST_SCOPE_DEV=""
HAS_USERS_SCOPE=""
SCOPES_DISPLAY=""
WORK_DIR=""
argc=$#
while [ "$argc" -gt 0 ]; do
    case "$1" in
        --exclude)
            set -- "$@" --exclude "$2"
            shift 2
            argc=$((argc - 2))
            ;;
        --scope)
            RAW_SCOPE="$2"
            # Guard non-empty: macOS /bin/sh treats `cd ""` as a no-op rather than an error.
            SCOPE=$(
                unset CDPATH
                [ -n "$RAW_SCOPE" ] && cd -- "$RAW_SCOPE" 2>/dev/null && pwd -P
            ) \
                || {
                    echo "error: scope not found: $RAW_SCOPE" >&2
                    exit 1
                }
            SCOPE_ID=$(/usr/bin/stat -f '%d:%i' "$SCOPE") || {
                echo "error: cannot stat scope: $SCOPE" >&2
                exit 1
            }
            SCOPE_DEV=${SCOPE_ID%%:*}
            if [ -z "$ALLOW_ROOT" ]; then
                case " $PROTECTED_IDS " in
                    *" $SCOPE_ID "*)
                        echo "error: refusing to dedupe '$SCOPE' -- that sweeps system/Apple areas." >&2
                        echo "       Use /Users (the default) or a subdirectory; pass --allow-root to override." >&2
                        exit 1
                        ;;
                esac
            fi
            if [ -z "$FIRST_SCOPE" ]; then
                if in_fclones_cache "$SCOPE"; then
                    echo "error: refusing '$SCOPE' as the first scope -- it is fclones' hash cache or inside it." >&2
                    echo "       An --apply keeps files it is swapping under the first scope, and a cache is" >&2
                    echo "       cleared by hand by deleting it. Give another directory as the first --scope." >&2
                    exit 1
                fi
                FIRST_SCOPE="$SCOPE"
                FIRST_SCOPE_DEV="$SCOPE_DEV"
                # Clones and displaced files wait here, outside the trees being deduped; see
                # open_work_dir in lib/apfs_syscalls.py. It sits under the first scope to
                # stay on the same volume as every scope, which a swap needs.
                WORK_DIR="$SCOPE/.apfsdedupe-work"
                SCOPES_DISPLAY="$SCOPE"
            else
                if [ "$SCOPE_DEV" != "$FIRST_SCOPE_DEV" ]; then
                    echo "error: all --scope paths must be on the same volume:" >&2
                    echo "       '$FIRST_SCOPE' and '$SCOPE' are on different filesystems." >&2
                    echo "       APFS clonefile cannot clone across volumes; run separately per volume." >&2
                    exit 1
                fi
                SCOPES_DISPLAY="$SCOPES_DISPLAY, $SCOPE"
            fi
            if [ "$SCOPE_ID" = "$USERS_ID" ]; then
                HAS_USERS_SCOPE=1
            fi
            set -- "$@" --scope "$SCOPE"
            shift 2
            argc=$((argc - 2))
            ;;
    esac
done

command -v fclones >/dev/null 2>&1 || {
    echo "error: fclones not found -- install with: brew install fclones" >&2
    exit 1
}

APPLY_ENGINE="$HERE/lib/apply.py"
PREFILTER_ENGINE="$HERE/lib/prefilter.py"
CACHE_LOCK_ENGINE="$HERE/lib/cache_lock.py"

# The engine needs Python 3.12 or newer. A scheduled job names the interpreter
# install-daily.sh found in APFS_DEDUPE_PYTHON; see lib/python.sh for where
# find_python looks otherwise.
# shellcheck source=lib/python.sh
. "$HERE/lib/python.sh"
find_python || exit 1

# Reading other users' files under /Users requires root; without it fclones
# silently skips what it cannot read, undercounting savings.
if [ "$(id -u)" -ne 0 ] && [ -n "$HAS_USERS_SCOPE" ]; then
    echo "note: not running as root; files you cannot read will be skipped. Use sudo for /Users." >&2
fi

REPORT=$(mktemp)
FCERR=$(mktemp)
# The prefilter's side: its stderr, its withheld clone sets, and fclones' input.
PFERR=$(mktemp)
SHARED=$(mktemp)
ROOTS=$(mktemp)
# Why the hash cache could not be locked, when it could not (lib/cache_lock.py).
LOCKWHY=$(mktemp)
# What lib/cache_lock.py has to say about the cache's size, when it has anything.
# Best effort: without it the note comes on fclones' stderr instead (an empty
# --note to lib/cache_lock.py), out of its usual place but still said.
LOCKNOTE=$(mktemp 2>/dev/null) || LOCKNOTE=""
# After a set -u abort, macOS /bin/sh enters an EXIT trap with a stale $?, so
# a run that stopped short would exit 0; RUN_COMPLETE tells the trap it did not.
RUN_COMPLETE=0
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; rm -f "$REPORT" "$FCERR" "$PFERR" "$SHARED" "$ROOTS" "$LOCKWHY" ${LOCKNOTE:+"$LOCKNOTE"}; exit "$_trap_rc"' EXIT INT TERM

# Cloud-backed files (iCloud Drive, third-party File Providers, Photos library
# originals) can be "dataless" -- evicted to the cloud, holding no local bytes.
# fclones hashes by reading, and reading a dataless file faults it back down from
# the cloud, so a scan over /Users could silently re-download gigabytes of
# deliberately-evicted content -- in a dry-run too, since the scan is fclones'.
# Keep those roots out of the scan by default; --include-cloud opts back in (only
# safe when they are fully downloaded locally). lib/apply.py additionally skips
# any dataless file that still reaches it. See docs/architecture.md.
if [ -z "$INCLUDE_CLOUD" ]; then
    set -- "$@" \
        --exclude '**/Library/Mobile Documents/**' \
        --exclude '**/Library/CloudStorage/**' \
        --exclude '**/*.photoslibrary/**'
fi

# The apply's own work directory: anything left there is not a duplicate to act on.
set -- "$@" --exclude '**/.apfsdedupe-work/**'

# Protected, churning, or machine-managed ~/Library data, excluded by default
# and re-included with --include-app-data. Two classes, same rationale (TCC-
# protected and a poor dedup target):
#   - app-private stores -- Mail, Messages, Safari, the per-app sandbox
#     Containers -- live databases holding little duplicate data and much that
#     is sensitive;
#   - OS-managed data -- Spotlight's index; the on-device intelligence/Siri,
#     identity, home-automation, and similar system stores; sandboxed daemon
#     data -- machine-generated and constantly rewritten, with nothing worth
#     deduping.
# With --include-app-data on an unattended scheduled job, macOS denies access to
# these (errno "Operation not permitted"); the denial lands at fclones' scan, so
# the wrapper folds those scan-time denials into one counted note (see the fclones
# call below) -- the engine never sees them, since denied paths never enter its
# JSON.
# NOTE: --include-app-data does not grant access -- only Full Disk Access does, and
# a LaunchDaemon (run via /bin/sh) cannot be granted it cleanly, so the way to dedup
# the TCC-protected user folders (Desktop/Documents/Downloads) is to run
# apfs-dedupe interactively from a terminal that has Full Disk Access. See
# docs/architecture.md.
if [ -z "$INCLUDE_APP_DATA" ]; then
    set -- "$@" \
        --exclude '**/Library/Mail/**' \
        --exclude '**/Library/Messages/**' \
        --exclude '**/Library/Safari/**' \
        --exclude '**/Library/Containers/**' \
        --exclude '**/Library/Group Containers/**' \
        --exclude '**/Library/Metadata/CoreSpotlight/**' \
        --exclude '**/Library/IntelligencePlatform/**' \
        --exclude '**/Library/Biome/**' \
        --exclude '**/Library/Trial/**' \
        --exclude '**/Library/DuetExpertCenter/**' \
        --exclude '**/Library/DoNotDisturb/**' \
        --exclude '**/Library/Suggestions/**' \
        --exclude '**/Library/Daemon Containers/**' \
        --exclude '**/Library/AppleMediaServices/**' \
        --exclude '**/Library/Assistant/**' \
        --exclude '**/Library/PersonalizationPortrait/**' \
        --exclude '**/Library/com.apple.aiml.instrumentation/**' \
        --exclude '**/Library/IdentityServices/**' \
        --exclude '**/Library/Accounts/**' \
        --exclude '**/Library/HomeKit/**' \
        --exclude '**/Library/Sharing/**' \
        --exclude '**/Library/StatusKit/**' \
        --exclude '**/Library/Weather/**' \
        --exclude '**/Library/Shortcuts/**'
fi

# The Trash holds files pending deletion -- cloning them shares storage about to
# be freed anyway, never a useful target -- and it is TCC-protected too. Excluded
# unconditionally: there is no case for deduping the Trash, so no opt-in.
set -- "$@" \
    --exclude '**/.Trash/**' \
    --exclude '**/.Trashes/**'

echo "Scanning $SCOPES_DISPLAY (files >= $MIN) with fclones..." >&2
# --no-ignore --hidden: build caches and dotfiles are exactly where the dupes
#   live, and fclones honours .gitignore + skips hidden by default.
# --one-fs: never group across volumes, where clonefile would silently fall
#   back to a full copy.
# "$@" holds the canonicalized scope paths and all --exclude pairs (user-passed
# plus the cloud-root, app-private, and Trash defaults), quoted so paths or
# globs with spaces stay single arguments and are never expanded against cwd.
#
# fclones' stderr is captured rather than streamed. A run without Full Disk Access
# is denied at readdir on every TCC-protected folder it meets (Desktop, Documents,
# Downloads), and fclones emits one "Failed to read dir ...: Permission denied /
# Operation not permitted" line per folder. Those paths never enter the JSON, so
# the engine -- which sees only the report -- cannot summarize them; the wrapper
# must. Left raw they bury the result, so by default fold them into one counted
# note carrying the same Full Disk Access advice the engine gives, and pass every
# other fclones line (its progress/summary, real warnings) straight through.
#
# --cache: fclones keeps each hash it computes, keyed by device, inode, size and
# mtime, in its cache directory (~/Library/Caches/fclones; root's is under
# /var/root), so a file unchanged since the last run is not read again. A stale
# entry can only put a file in the wrong group, and the apply compares the bytes
# before it changes anything. fclones never prunes the cache; past 4 GiB
# lib/cache_lock.py clears it under the lock below, before fclones starts.
#
# The cached fclones is started through lib/cache_lock.py, which locks the cache
# and becomes fclones, so of two runs at once the second no longer fails on
# fclones' own database lock. Its two codes are ones fclones never exits with;
# anything else is fclones' status, passed on as it is. LOCK_RC carries the
# outcome out of the stderr capture around this call, for what follows the scan.
#
# 75, another run holds the cache: this run does nothing and says so (after the
# scan, where its stderr is the terminal's). Two runs over one scope would share
# its work directory, where the second can take the first one's displaced
# originals for leftovers. 73, the cache cannot be locked at all: no other run
# is known to be at work, so the scan goes on without the cache.
LOCK_RC=0
fclones_group() {
    if [ -n "$CACHE" ]; then
        lock_rc=0
        "$PYTHON" -I "$CACHE_LOCK_ENGINE" --why "$LOCKWHY" \
            --note "$LOCKNOTE" -- \
            fclones group --cache --no-ignore --hidden --one-fs --min "$MIN" --format json "$@" \
            || lock_rc=$?
        case "$lock_rc" in
            75)
                LOCK_RC=75
                return 75
                ;;
            73) LOCK_RC=73 ;;
            *) return "$lock_rc" ;;
        esac
    fi
    fclones group --no-ignore --hidden --one-fs --min "$MIN" --format json "$@"
}

# The prefilter (lib/prefilter.py) lists the scopes first and holds back all but
# one file of each set that already shares one data stream -- the clones an
# earlier run made -- so a re-run does not hash them again. It gives fclones the
# rest on stdin: the directories holding nothing withheld, which fclones walks as
# usual, and the files of the few that do. It reads the same --scope and --exclude
# arguments, and fclones still applies every filter to what it is given. When
# nothing is withheld, or the prefilter cannot run here (status 3, reason on
# stderr), the scan is the plain fclones walk.
rc=0
prc=0
USE_SHARED=""
scan_start=$(date +%s)
if [ -n "$PREFILTER" ]; then
    "$PYTHON" "$PREFILTER_ENGINE" --min "$MIN" --shared-out "$SHARED" "$@" \
        >"$ROOTS" 2>"$PFERR" || prc=$?
    if [ "$prc" -eq 0 ] && [ -s "$ROOTS" ]; then
        USE_SHARED=1
    elif [ "$prc" -ne 0 ] && [ "$prc" -ne 3 ]; then
        echo "warning: the prefilter failed (status $prc); hashing every file." >&2
    fi
fi
if [ -n "$USE_SHARED" ]; then
    # fclones reads its paths from --stdin ($ROOTS); drop the --scope pairs so
    # it does not walk the full scopes on top of the prefiltered list.
    argc=$#
    while [ "$argc" -gt 0 ]; do
        case "$1" in
            --exclude)
                set -- "$@" --exclude "$2"
                shift 2
                argc=$((argc - 2))
                ;;
            --scope)
                shift 2
                argc=$((argc - 2))
                ;;
        esac
    done
    fclones_group "$@" --stdin <"$ROOTS" >"$REPORT" 2>"$FCERR" || rc=$?
else
    # Plain walk: strip the --scope tags so each canonical path (always starting
    # with /) becomes a positional path argument for fclones.
    argc=$#
    while [ "$argc" -gt 0 ]; do
        case "$1" in
            --exclude)
                set -- "$@" --exclude "$2"
                shift 2
                argc=$((argc - 2))
                ;;
            --scope)
                set -- "$@" "$2"
                shift 2
                argc=$((argc - 2))
                ;;
        esac
    done
    fclones_group "$@" >"$REPORT" 2>"$FCERR" || rc=$?
fi
scan_secs=$(($(date +%s) - scan_start))
if [ "$LOCK_RC" -eq 75 ]; then
    echo "note: another apfs-dedupe run is in progress (it holds the hash cache); this run did nothing." >&2
    RUN_COMPLETE=1
    exit 0
fi
if [ -n "$LOCKNOTE" ] && [ -s "$LOCKNOTE" ]; then
    cat "$LOCKNOTE" >&2 || true
fi
case "$LOCK_RC" in
    73) echo "note: cannot lock the hash cache ($(head -n1 "$LOCKWHY" 2>/dev/null || true)); this scan hashed without it." >&2 ;;
esac
if [ -n "$PREFILTER" ] && [ -s "$PFERR" ]; then
    cat "$PFERR" >&2
fi

# Match the OS strerror text, not fclones' surrounding wording: the errno string
# is stable across fclones versions. It is English here because launchd jobs run
# in the C locale and an interactive shell is overwhelmingly English; a non-English
# interactive run simply falls through to the raw passthrough below, never silence.
# A non-zero fclones exit is a real failure (bad args, crash), not a denial it
# recovered from, so replay everything and propagate it rather than hide it behind
# a summary. --verbose also keeps the raw lines.
PERM_RE='Permission denied|Operation not permitted'
if [ "$rc" -ne 0 ] || [ -n "$VERBOSE" ]; then
    cat "$FCERR" >&2
else
    denied=$(grep -cE "$PERM_RE" "$FCERR" 2>/dev/null || true)
    grep -vE "$PERM_RE" "$FCERR" >&2 || true
    if [ "${denied:-0}" -gt 0 ]; then
        echo "note: $denied folder(s) could not be read (privacy protection or permissions) and were skipped." >&2
        echo "      To include privacy-protected folders (Desktop, Documents, Downloads, ...), run" >&2
        echo "      apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run" >&2
        echo "      cannot reach them. Re-run with --verbose to list them." >&2
    fi
fi
if [ "$rc" -ne 0 ]; then
    # A cache fclones cannot open stays that way, run after run, until someone
    # clears it. Clearing (lib/cache_lock.py) narrows the one way it gets there
    # but does not close it; the cache is only hashes, so say it is safe to clear.
    # fclones names the path; the last ": " on its line ends it, and when that
    # cannot be told the line goes without it.
    if [ -n "$CACHE" ] && [ "$LOCK_RC" -ne 73 ] && grep -q 'Failed to open hash database' "$FCERR" 2>/dev/null; then
        fc_path=$(sed -n 's/.*Failed to open hash database at \(.*\): [^:]*$/\1/p' "$FCERR" | head -n1)
        echo "note: fclones could not open its hash cache${fc_path:+ ($fc_path)}; with no run using it, removing its conf, db and snap.* files is safe, and the next run rebuilds it." >&2
    fi
    echo "error: fclones exited with status $rc" >&2
    exit "$rc"
fi

# Files fclones actually considered (after the --min filter), read best-effort
# from its scan log to put a scan-size figure in the run summary. This is the one
# place the wrapper reads fclones' wording rather than a stable errno string
# (contrast the denial fold above, where matching the wrong text would hide real
# denials): it is purely informational, so a wording change in a future fclones
# just drops the count from the summary -- the engine then reports the duration
# alone -- never a wrong number and never a failure. English-only like the rest
# (C-locale launchd jobs, overwhelmingly-English interactive shells). Commas in
# large counts are stripped; anything not left a clean integer is discarded.
# Anchored on fclones' exact "Found N (SIZE) files matching selection criteria"
# shape (the count is always followed by the size in parens): a format that does
# not match drops the count rather than capturing a partial number.
files_scanned=$(sed -n 's/.*Found \([0-9][0-9,]*\) (.*files matching selection criteria.*/\1/p' "$FCERR" | tail -n1 | tr -d ',')
case "$files_scanned" in
    '' | *[!0-9]*) files_scanned="" ;;
esac

if [ -z "$APPLY" ]; then
    echo >&2
    echo "DRY RUN -- no scanned file changed. Re-run with --apply to reclaim the space below." >&2
    echo >&2
fi

# Engine flags. The --exclude pass-through args in "$@" were consumed by the
# fclones call above, so the positional list is free to reuse for the engine's
# argv -- quoted, so nothing re-splits.
set --
# With --report-busy the engine exits 75 when it stopped because another run is
# applying in this scope, so nothing below (the snapshot advice) applies.
[ -n "$APPLY" ] && set -- "$@" --apply --work-dir "$WORK_DIR" --report-busy
[ -n "$VERBOSE" ] && set -- "$@" --verbose
set -- "$@" --scan-seconds "$scan_secs"
[ -n "$files_scanned" ] && set -- "$@" --files-scanned "$files_scanned"
[ -n "$USE_SHARED" ] && set -- "$@" --shared "$SHARED"
engine_rc=0
"$PYTHON" "$APPLY_ENGINE" "$@" <"$REPORT" || engine_rc=$?
if [ "$engine_rc" -eq 75 ]; then
    RUN_COMPLETE=1
    exit 0
elif [ "$engine_rc" -ne 0 ]; then
    exit "$engine_rc"
fi

# After an --apply, APFS/Time Machine *local* snapshots (taken hourly) are
# copy-on-write and pin the blocks they captured, so blocks just freed can stay
# attached to a snapshot instead of returning to free space -- `df` then shows
# little change and the reclaim looks like it failed. Surface that once when
# local snapshots are present. A note only: never delete snapshots, which is a
# data-retention decision for the operator. See README ("Why didn't free space
# change? Snapshots"). (The grep sits in the `if` condition, so a
# no-match exit doesn't trip `set -e`.)
if [ -n "$APPLY" ] && tmutil listlocalsnapshots / 2>/dev/null | grep -q 'com\.apple\.TimeMachine'; then
    echo >&2
    echo "note: local Time Machine snapshots may still hold the space reclaimed above" >&2
    echo "      until they expire (~24h, sooner under disk pressure). To reclaim it now" >&2
    echo "      without touching your backups:" >&2
    echo "        sudo tmutil thinlocalsnapshots /System/Volumes/Data 21474836480 4" >&2
    echo "      See the README section \"Why didn't free space change? Snapshots\"." >&2
fi
RUN_COMPLETE=1
