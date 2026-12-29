#!/bin/sh
# Install (or remove) a scheduled apfs-dedupe run that reclaims space from
# duplicates created since the last run. Two modes:
#
#   per-user (default)  a LaunchAgent that runs as you, daily at 02:00, over your
#                       home directory. No root; only touches files you own.
#   --system            a LaunchDaemon that runs as root, daily at 02:00, over all
#                       of /Users (every account). Needs sudo to install.
#
#   ./install-daily.sh                            # per-user agent; scope defaults to $HOME
#   ./install-daily.sh --scope DIR                # per-user agent, custom scope (repeatable)
#   ./install-daily.sh --print                    # preview what would be installed; install nothing
#   ./install-daily.sh --uninstall                # remove the per-user agent
#   --system installs over /Users by default. For required environment settings
#   and preview/install commands, see "Schedule a daily run" in the README.
#   sudo ./install-daily.sh --system --uninstall  # remove the all-users daemon
#
# Both use the CLI's safe defaults: cloud-backed roots (so nothing is faulted
# down from the cloud), the protected and machine-managed ~/Library data
# (app-private Mail/Messages/Safari/containers plus OS-managed stores like the
# Spotlight index and daemon containers -- TCC-protected, poor dedup targets),
# and the Trash are excluded. They differ
# in the work floor: the per-user agent uses --git (--min 1) to catch the many
# small files where savings hide on a dev machine, while the all-users daemon
# uses --min 1M -- a nightly whole-/Users rescan at --min 1 would hash hundreds
# of thousands of files for diminishing return, and the large recurring
# duplication on a shared host (simulator clones, cached asset bundles) is all
# well above 1M. The first run does the real work; later runs are cheap because
# already-cloned files are detected and skipped.
#
# Each --exclude GLOB adds to those defaults: the job hands it to apfs-dedupe.sh's
# own --exclude. A clone replaces a duplicate with a new inode and a fresh ctime,
# keeping its bytes and mtime, so a process that compares inode or ctime to spot
# edits -- a build tool guarding its sources during a build -- reads every
# replaced file as edited. Exclude the trees such a process may be reading while
# a scheduled run is still going.
#
# Both are AC-gated (--require-ac): a scheduled run that lands on battery -- e.g. a
# laptop during a power outage -- skips and defers to the next run on AC, so this
# best-effort cleanup never drains the battery. A desktop always reads as AC and so
# never skips. Only the run's start is gated: a sweep already in progress when AC is
# later lost runs to completion.
#
# A LaunchAgent runs only while you are logged in (a sleeping Mac runs it at next
# wake); a LaunchDaemon runs regardless of login, which is what an unattended
# all-users host wants. Output is appended to ~/Library/Logs/apfs-dedupe.log
# (agent) or /Library/Logs/apfs-dedupe.log (daemon), and bounded so it cannot grow
# without limit: the daemon's root-owned log via a macOS-native newsyslog rule, the
# agent's via size-capped self-rotation in apfs-dedupe.sh (newsyslog would need the
# root the agent install refuses). See docs/architecture.md.
set -eu

SYSTEM_PATH=/usr/bin:/bin:/usr/sbin:/sbin
CALLER_PATH=${PATH:-$SYSTEM_PATH}
# Option parsing also invokes commands before we know the final mode.
export PATH="$SYSTEM_PATH"
HERE=$(dirname -- "$0" && printf .)
HERE=${HERE%??}
case "$HERE" in /*) ;; *) HERE="$(pwd -P)/$HERE" ;; esac

# Escape the three characters that would break the plist XML. Paths with spaces
# are fine inside an XML <string>; &, <, > are not, so a home or repo path
# containing them stays well-formed. Command substitution drops trailing
# newlines, so a glob or scope ending in one is scheduled without it.
xml_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# POSIX sh has no arrays, so repeatable options (--exclude and --scope)
# accumulate straight into their slice of the plist's ProgramArguments: one flag
# <string> and one value <string> each, in the order given, so launchd hands the
# wrapper every glob or path as a single argument that no shell expands.
EXCLUDE_XML=""
add_exclude() {
    # The plist passes a separate argument, which the wrapper requires to be nonempty.
    : "${1:?--exclude needs a GLOB}"
    EXCLUDE_XML="$EXCLUDE_XML$(printf '\n        <string>--exclude</string>\n        <string>%s</string>' "$(xml_escape "$1")")"
}

# Resolve each --scope to an absolute, real path (validating it exists) and
# check all scopes sit on one volume. launchd runs the job from its own working
# directory, so a relative scope stored in the plist would later resolve against
# the wrong directory; checking same-volume here catches misconfigured jobs at
# install time instead of failing silently at 02:00.
SCOPE_XML=""
SCOPES_DISPLAY=""
FIRST_SCOPE=""
FIRST_SCOPE_DEV=""
add_scope() {
    _raw="$1"
    # Guard non-empty: macOS /bin/sh treats `cd ""` as a no-op rather than an error.
    _resolved=$(
        unset CDPATH
        [ -n "$_raw" ] && cd -- "$_raw" 2>/dev/null && pwd -P
    ) \
        || {
            echo "error: scope not found: $_raw" >&2
            exit 1
        }
    _scope_id=$(/usr/bin/stat -f '%d:%i' "$_resolved") || {
        echo "error: cannot stat scope: $_resolved" >&2
        exit 1
    }
    require_unprotected_scope "$_scope_id" "$_resolved" "Give another directory as --scope." || exit 1
    _dev=${_scope_id%%:*}
    if [ -z "$FIRST_SCOPE" ]; then
        # apfs-dedupe.sh refuses this scope too; refused here, the job does not
        # fail every night instead.
        if in_fclones_cache "$_resolved"; then
            echo "error: refusing '$_resolved' as the first scope -- it is fclones' hash cache or inside it." >&2
            echo "       Give another directory as the first --scope." >&2
            exit 1
        fi
        FIRST_SCOPE="$_resolved"
        FIRST_SCOPE_DEV="$_dev"
        SCOPES_DISPLAY="$_resolved"
    else
        if [ "$_dev" != "$FIRST_SCOPE_DEV" ]; then
            echo "error: all --scope paths must be on the same volume:" >&2
            echo "       '$FIRST_SCOPE' and '$_resolved' are on different filesystems." >&2
            echo "       APFS clonefile cannot clone across volumes; scan one volume per job." >&2
            exit 1
        fi
        SCOPES_DISPLAY="$SCOPES_DISPLAY, $_resolved"
    fi
    SCOPE_XML="$SCOPE_XML$(printf '\n        <string>--scope</string>\n        <string>%s</string>' "$(xml_escape "$_resolved")")"
}

MODE="user"
SYSTEM_PYTHON_ROOT=
SYSTEM_ENV_XML=
MIN=""
ACTION="install"
# Each option is taken off the front of the arguments as it is read; a scope's
# raw path goes back on the end, so after the loop the arguments are the scopes,
# in order. They are checked only then, once the last action given is known: an
# uninstall uses no scope and is never refused over one (gone, inside the cache,
# on another volume), while --uninstall ... --print still checks them.
argc=$#
# An option's value has to be among the arguments still to be read, not a scope
# already put on the end; ${2:?} at each use still refuses an empty one.
need_value() {
    [ "$argc" -ge 2 ] || {
        echo "$1" >&2
        exit 2
    }
}
while [ "$argc" -gt 0 ]; do
    case "$1" in
        --system)
            MODE="system"
            shift
            argc=$((argc - 1))
            ;;
        --scope)
            need_value "--scope needs a PATH"
            set -- "$@" "${2:?--scope needs a PATH}"
            shift 2
            argc=$((argc - 2))
            ;;
        --scope=*)
            # Empty is refused here, since an uninstall checks no scope later.
            [ -n "${1#--scope=}" ] || {
                echo "--scope needs a PATH" >&2
                exit 2
            }
            set -- "$@" "${1#--scope=}"
            shift
            argc=$((argc - 1))
            ;;
        --min)
            need_value "--min needs a SIZE"
            MIN="${2:?--min needs a SIZE}"
            shift 2
            argc=$((argc - 2))
            ;;
        --min=*)
            MIN="${1#--min=}"
            shift
            argc=$((argc - 1))
            ;;
        --exclude)
            need_value "--exclude needs a GLOB"
            add_exclude "$2"
            shift 2
            argc=$((argc - 2))
            ;;
        --exclude=*)
            add_exclude "${1#--exclude=}"
            shift
            argc=$((argc - 1))
            ;;
        --print)
            ACTION="print"
            shift
            argc=$((argc - 1))
            ;;
        --uninstall)
            ACTION="uninstall"
            shift
            argc=$((argc - 1))
            ;;
        -h | --help)
            sed -n '2,/^set -eu/p' "$0" | sed -e '/^set -eu/d' -e 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            exit 2
            ;;
    esac
done

unsafe_path() {
    printf 'error: unsafe --system path: %s (%s)\n' "$1" "$2" >&2
    return 1
}

startup_device() {
    # With ownership disabled, macOS can report misleading file owners.
    info=$(/usr/sbin/diskutil info -plist "$1") \
        && [ "$(printf '%s' "$info" | /usr/bin/plutil -extract GlobalPermissionsEnabled raw -expect bool -o - -)" = true ] \
        && bad=$(/usr/bin/find -P "$1" -prune \( ! -uid 0 -o -acl -o -perm +022 \) -print) \
        && [ -z "$bad" ] || unsafe_path "$1" "cannot confirm startup volume ownership" || return 1
    /usr/bin/stat -f %d "$1"
}

trusted_path() (
    boundary=${2:-}
    pending=${1#"$boundary"/}
    [ "$pending" != "$1" ] || unsafe_path "$1" "expected an absolute path inside ${boundary:-/}" || return 1
    resolved=$boundary
    links=0
    while [ -n "$pending" ]; do
        part=${pending%%/*}
        pending=${pending#"$part"}
        pending=${pending#/}
        [ -d "${resolved:-/}" ] || unsafe_path "$resolved" "expected a directory" || return 1
        case "$part" in
            "" | .) continue ;;
            ..)
                [ -z "$boundary" ] || [ "$resolved" != "$boundary" ] || unsafe_path "$1" "outside $boundary" || return 1
                resolved=${resolved%/*}
                continue
                ;;
            *[[:cntrl:]]*)
                unsafe_path "$1" "control character in path"
                return 1
                ;;
        esac
        entry="$resolved/$part"
        device=$(/usr/bin/stat -f %d "$entry") \
            && { [ "$device" = "$SYSTEM_DEVICE" ] || [ "$device" = "$DATA_DEVICE" ]; } \
            && bad=$(/usr/bin/find -P "$entry" -prune \( ! -uid 0 -o -acl -o -perm +022 \) -print) \
            && [ -z "$bad" ] || unsafe_path "$entry" "expected a root-owned startup disk path without group/other writes or ACLs" || return 1
        if [ ! -L "$entry" ]; then
            resolved=$entry
            continue
        fi
        links=$((links + 1))
        [ "$links" -le 32 ] && target=$(/usr/bin/readlink -n "$entry" && printf .) \
            || unsafe_path "$entry" "cannot resolve symlink" || return 1
        target=${target%.}
        case "$target" in
            "$boundary" | "$boundary"/*)
                resolved=$boundary
                target=${target#"$boundary"}
                ;;
            /*)
                unsafe_path "$entry" "link leaves $boundary"
                return 1
                ;;
        esac
        pending=${target#/}${pending:+/$pending}
    done
    printf '%s\n' "${resolved:-/}"
)

trusted_tree() {
    # Inspect entries before descending. A mounted directory can change which
    # ownership rules apply even when its ancestors are on the startup disk.
    # Known limitation: If find reads a file's other metadata but the ACL read
    # fails, find reports no ACL and the ACL check passes.
    # shellcheck disable=SC2016
    bad=$(/usr/bin/find -P "$1" \( ! -uid 0 -o -acl -o -perm +022 -o -name '*[[:cntrl:]]*' \
        -o ! \( -type d -o -type f -o -type l \) \
        -o \( -type d ! -exec /bin/sh -c '[ "$(/usr/bin/stat -f %d "$3")" = "$1" ] ||
            [ "$(/usr/bin/stat -f %d "$3")" = "$2" ]' sh "$SYSTEM_DEVICE" "$DATA_DEVICE" {} \; \) \) -print -quit) \
        && [ -z "$bad" ] || unsafe_path "${bad:-$1}" "cannot trust tree entry" || return 1
    symlinks=$(/usr/bin/find -P "$1" -type l -print) || return 1
    while IFS= read -r link; do
        [ -z "$link" ] || trusted_path "$link" "$1" >/dev/null || return 1
    done <<LINKS
$symlinks
LINKS
}

system_preflight() {
    SYSTEM_DEVICE=$(startup_device /) && DATA_DEVICE=$(startup_device /System/Volumes/Data) || return 1
    HERE=$(trusted_path "$HERE") && lib=$(trusted_path "$HERE/lib" "$HERE") && trusted_tree "$lib" || return 1
    [ "$(trusted_path "$HERE/apfs-dedupe.sh" "$HERE")" = "$HERE/apfs-dedupe.sh" ] \
        && [ -f "$HERE/apfs-dedupe.sh" ] && [ -x "$HERE/apfs-dedupe.sh" ] \
        || unsafe_path "$HERE/apfs-dedupe.sh" "expected a regular executable beside lib/" || return 1
    for helper in apfs_syscalls.py apply.py apply_requirements.sh cache_scope.sh engine.sh prefilter.py protected_scopes.sh python.sh writer_scan.py; do
        [ -f "$HERE/lib/$helper" ] || unsafe_path "$HERE/lib/$helper" "missing runtime file" || return 1
    done
    SYSTEM_PYTHON_ROOT=$(trusted_path "$APFS_DEDUPE_PYTHON_ROOT") || return 1
    # CPython uses a colon in PYTHONHOME to separate two prefixes.
    case "$SYSTEM_PYTHON_ROOT" in
        *:*) unsafe_path "$SYSTEM_PYTHON_ROOT" "Python root must not contain a colon" || return 1 ;;
    esac
    trusted_tree "$SYSTEM_PYTHON_ROOT" || return 1
    PYTHON=$(trusted_path "$APFS_DEDUPE_PYTHON") || return 1
    [ "${PYTHON#"$SYSTEM_PYTHON_ROOT"/}" != "$PYTHON" ] || unsafe_path "$PYTHON" "outside $SYSTEM_PYTHON_ROOT" || return 1
    if [ "$ACTION" != uninstall ]; then
        FCLONES=$(trusted_path "$APFS_DEDUPE_FCLONES") || return 1
        [ -f "$FCLONES" ] && [ -x "$FCLONES" ] || unsafe_path "$FCLONES" "expected an executable file" || return 1
    fi
    [ -f "$PYTHON" ] && [ -x "$PYTHON" ] || unsafe_path "$PYTHON" "expected an executable file" || return 1
    # shellcheck source=lib/python.sh
    . "$HERE/lib/python.sh"
    HOME='' run_python -c '
import sys
sys.exit(not (sys.version_info >= (3, 12) and sys.base_prefix == sys.base_exec_prefix == sys.argv[1]))
' "$SYSTEM_PYTHON_ROOT" || unsafe_path "$PYTHON" "expected Python 3.12+ in $SYSTEM_PYTHON_ROOT"
}

INSTALLER_UID=$(/usr/bin/id -u) || {
    echo "error: cannot determine the installer user ID." >&2
    exit 1
}

# Refuse before restoring caller PATH so root never runs per-user preflight tools.
if [ "$MODE" = user ] && [ "$INSTALLER_UID" -eq 0 ]; then
    if [ "$ACTION" = uninstall ]; then
        echo "error: uninstall the per-user agent as the account that installed it." >&2
    else
        echo "error: run this as your normal user, not root." >&2
        echo "       Per-user install sets up a LaunchAgent that runs as you and needs no" >&2
        echo "       privileges. For an all-users sweep, see the README's system setup." >&2
    fi
    exit 1
fi

if [ "$MODE" = user ]; then
    export PATH="$CALLER_PATH"
    HERE=$(cd -- "$HERE" && pwd)
    # shellcheck source=lib/python.sh
    . "$HERE/lib/python.sh"
elif [ "$ACTION" != uninstall ]; then
    if [ -z "${APFS_DEDUPE_PYTHON_ROOT:-}" ] || [ -z "${APFS_DEDUPE_PYTHON:-}" ] || [ -z "${APFS_DEDUPE_FCLONES:-}" ]; then
        printf '%s\n' 'error: --system requires APFS_DEDUPE_PYTHON_ROOT, APFS_DEDUPE_PYTHON, and APFS_DEDUPE_FCLONES.' \
            '       See "Schedule a daily run" in README.md for the required paths.' >&2
        exit 1
    fi
    system_preflight || exit 1
    SYSTEM_ENV_XML=$(printf '\n        <key>APFS_DEDUPE_FCLONES</key>\n        <string>%s</string>\n        <key>APFS_DEDUPE_SYSTEM_PYTHON_ROOT</key>\n        <string>%s</string>' \
        "$(xml_escape "$FCLONES")" "$(xml_escape "$SYSTEM_PYTHON_ROOT")")
fi
TOOL="$HERE/apfs-dedupe.sh"

# Per-user agent (default) vs all-users daemon (--system) differ in launchd
# domain, plist location, log path, default scope, default dedup work floor, and
# how the log is bounded; see the header comment for the why. WORK_FLAGS_XML is
# the mode-specific slice of the plist's ProgramArguments, between the shared
# --apply and --scope SCOPE. The log-rotation split leans on the OS's own rotator
# where it can reach: the root daemon log gets a newsyslog rule (NEWSYSLOG_CONF);
# the agent log can't (newsyslog needs root the agent install refuses), so the
# agent self-rotates and LOG_ENV_XML points it at its log via APFS_DEDUPE_LOGFILE.
if [ "$MODE" = "system" ]; then
    LABEL="com.curlewlabs.apfs-dedupe.system"
    PLIST="/Library/LaunchDaemons/$LABEL.plist"
    LOG="/Library/Logs/apfs-dedupe.log"
    NEWSYSLOG_CONF="/etc/newsyslog.d/com.curlewlabs.apfs-dedupe.conf"
    LOG_ENV_XML=""
    DOMAIN="system"
    DEFAULT_SCOPE="/Users"
    : "${MIN:=1M}"
    WORK_FLAGS_XML=$(printf '        <string>--min</string>\n        <string>%s</string>' "$(xml_escape "$MIN")")
else
    LABEL="com.curlewlabs.apfs-dedupe.daily"
    PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
    LOG="$HOME/Library/Logs/apfs-dedupe.log"
    NEWSYSLOG_CONF=""
    LOG_ENV_XML=$(printf '\n        <key>APFS_DEDUPE_LOGFILE</key>\n        <string>%s</string>' "$(xml_escape "$LOG")")
    DOMAIN="gui/$INSTALLER_UID"
    DEFAULT_SCOPE="$HOME"
    if [ -n "$MIN" ]; then
        WORK_FLAGS_XML=$(printf '        <string>--min</string>\n        <string>%s</string>' "$(xml_escape "$MIN")")
    else
        WORK_FLAGS_XML=$(printf '        <string>--git</string>')
    fi
fi

if [ "$ACTION" != "uninstall" ]; then
    # shellcheck source=lib/protected_scopes.sh
    . "$HERE/lib/protected_scopes.sh"
    PROTECTED_IDS=$(protected_scope_ids "") || exit 1
    # shellcheck source=lib/cache_scope.sh
    . "$HERE/lib/cache_scope.sh"
    for scope in "$@"; do
        add_scope "$scope"
    done
    if [ -z "$SCOPE_XML" ]; then
        add_scope "$DEFAULT_SCOPE"
    fi
fi

# The interpreter the scheduled job runs the engine with, recorded by absolute
# path in APFS_DEDUPE_PYTHON: launchd starts the job with a PATH of its own, on
# which python3 can be another, older interpreter than the one found here.
# --uninstall writes no job, so it needs none.
if [ "$MODE" = user ] && [ "$ACTION" != "uninstall" ]; then
    find_python || exit 1
    # The interpreter itself, as it names itself: what PATH found can be a
    # relative path, or a launcher such as a pyenv shim that picks its Python
    # from an environment and working directory launchd does not reproduce.
    PYTHON=$(run_python -c 'import sys; print(sys.executable)')
    case "$PYTHON" in
        /*) ;;
        *)
            echo "error: python3 does not report an absolute path for itself (got '$PYTHON')." >&2
            exit 1
            ;;
    esac
fi

# PATH for the LaunchAgent. launchd supplies a minimal PATH
# that excludes Homebrew, where fclones is installed, so the job would fail
# "fclones not found" without this. Prepend the dirs of the
# fclones/python3 we can resolve now to the usual Homebrew (Apple-silicon and
# Intel; APFS_DEDUPE_BREW_BINS) and system locations, so the job finds the same
# tools the installing shell has.
job_path() {
    p=""
    for dir in $APFS_DEDUPE_BREW_BINS; do
        p="$p$dir:"
    done
    p="${p}/usr/bin:/bin:/usr/sbin:/sbin"
    for tool in fclones python3; do
        dir=$(command -v "$tool" 2>/dev/null) || continue
        dir=$(dirname -- "$dir")
        case ":$p:" in
            *":$dir:"*) ;;
            *) p="$dir:$p" ;;
        esac
    done
    printf '%s' "$p"
}

if [ "$ACTION" != uninstall ]; then
    # shellcheck source=lib/apply_requirements.sh
    . "$HERE/lib/apply_requirements.sh"
    require_apply_macos || exit 1

    # shellcheck source=lib/engine.sh
    . "$HERE/lib/engine.sh"
    require_engine "$HERE" || exit 1
    "$ENGINE" require-apfs "$FIRST_SCOPE" || exit 1

    JOB_PATH=$SYSTEM_PATH
    [ "$MODE" = system ] || JOB_PATH=$(job_path)
    # A relative PATH entry is evaluated from launchd's working directory,
    # and functions from the installing shell are not available in the job.
    if [ "$MODE" = user ] && ! (cd / && /usr/bin/env -i PATH="$JOB_PATH" /bin/sh -c 'command -v fclones >/dev/null'); then
        echo "error: fclones not found on the scheduled job's PATH ($JOB_PATH)." >&2
        exit 1
    fi
fi

gen_plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$(xml_escape "$LABEL")</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>$(xml_escape "$TOOL")</string>
        <string>--apply</string>
        <string>--require-ac</string>
$WORK_FLAGS_XML$EXCLUDE_XML$SCOPE_XML
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$(xml_escape "$JOB_PATH")</string>
        <key>APFS_DEDUPE_PYTHON</key>
        <string>$(xml_escape "$PYTHON")</string>$LOG_ENV_XML$SYSTEM_ENV_XML
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>2</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>$(xml_escape "$LOG")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$LOG")</string>
    <key>RunAtLoad</key>
    <false/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>LowPriorityIO</key>
    <true/>
    <key>Nice</key>
    <integer>10</integer>
</dict>
</plist>
PLIST
}

# The newsyslog rotation rule for the --system daemon log, dropped into
# /etc/newsyslog.d so macOS's own log rotator (root, runs periodically) bounds it.
# This is the OS-native fit for a root-owned log and what an operator auditing
# /etc/newsyslog.d expects to find -- the agent log can't use it (the conf needs
# the root the agent install refuses) and self-rotates in apfs-dedupe.sh instead.
# Columns: logfile owner:group mode count size(KB) when flags. PRIVACY-CRITICAL:
# the daemon log is root:wheel 0600 because it names paths under every user's home;
# the owner:group and mode columns recreate each rotated archive the same way, so
# compression never widens read access -- do not relax 600 here. Size-triggered at
# 1 MiB (1024 KB), keep 7 generations; '*' disables the time trigger, so a near-empty
# log is never rotated on a clock. Flags NZ: Z gzips each archive; N marks "no process
# to signal" -- without it newsyslog SIGHUPs syslogd on every rotation, but syslogd
# does not write this log (launchd/apfs-dedupe does) and could not be usefully
# notified anyway. See docs/architecture.md.
gen_newsyslog_conf() {
    printf '%s\n' \
        "# apfs-dedupe --system daemon log rotation -- bounds $LOG." \
        "# Installed by install-daily.sh --system; removed by --system --uninstall." \
        "$LOG  root:wheel  600  7  1024  *  NZ"
}

# --print previews exactly what an install would drop, so it can be reviewed before
# the root write: the plist always, plus (for --system) the newsyslog rule.
if [ "$ACTION" = "print" ]; then
    gen_plist
    if [ "$MODE" = "system" ]; then
        echo
        echo "# ---- $NEWSYSLOG_CONF ----"
        gen_newsyslog_conf
    fi
    exit 0
fi

# Installing or removing the system daemon writes /Library/LaunchDaemons and the
# system launchd domain, both root-only. --print never does (handled above), so
# it stays usable without sudo as the preview/test seam.
if [ "$MODE" = "system" ] && [ "$INSTALLER_UID" -ne 0 ]; then
    echo "error: --system $ACTION needs root (writes /Library/LaunchDaemons and the" >&2
    echo "       system launchd domain). Re-run with sudo." >&2
    exit 1
fi

# For --uninstall: remove fclones' hash cache files, found with HOME set to $1,
# or say why they were left.
clear_fclones_cache() {
    # shellcheck source=lib/engine.sh
    . "$HERE/lib/engine.sh"
    if require_engine "$HERE"; then
        HOME=$1 "$ENGINE" clear-cache || true
    else
        echo "fclones' hash cache, if there is one, was left in place."
    fi
}

if [ "$ACTION" = "uninstall" ]; then
    service="$DOMAIN/$LABEL"
    if ! unload_error=$(launchctl bootout "$service" 2>&1); then
        print_status=0
        launchctl print "$service" >/dev/null 2>&1 || print_status=$?
        # A LaunchAgent can be staged on disk while its GUI domain is absent.
        # On headless Macs launchctl can report the service lookup as 125;
        # allow cleanup only when the domain lookup also confirms it is absent.
        if [ "$MODE:$print_status" = "user:125" ]; then
            domain_status=0
            launchctl print "$DOMAIN" >/dev/null 2>&1 || domain_status=$?
            [ "$domain_status" -ne 112 ] || print_status=112
        fi
        # 113 means no such service. For a per-user agent, 112 also means
        # no such domain. Anything else could leave a daily apply registered.
        case "$MODE:$print_status" in
            *:113 | user:112) ;;
            *)
                printf 'error: could not unload %s: %s\n' "$service" "$unload_error" >&2
                exit 1
                ;;
        esac
    fi
    rm -f "$PLIST"
    if [ "$MODE" = "system" ]; then
        rm -f "$NEWSYSLOG_CONF"
        echo "Removed the all-users apfs-dedupe daemon ($LABEL)."
    else
        echo "Removed the daily apfs-dedupe agent ($LABEL)."
    fi
    # fclones' hash cache goes too: the engine's clear-cache removes the files a
    # run clears past 4 GiB, under the same lock, and says what became of it. It
    # finds the cache as a run does, from $HOME; for the daemon, from root's
    # account with HOME empty, since sudo can pass on the caller's HOME. As root
    # it runs only from a tree system_preflight has checked.
    if [ "$MODE" = user ]; then
        clear_fclones_cache "$HOME"
    elif [ -n "${APFS_DEDUPE_PYTHON_ROOT:-}" ] && [ -n "${APFS_DEDUPE_PYTHON:-}" ] && system_preflight; then
        clear_fclones_cache ''
    else
        echo "Left the root fclones cache in place. Cache cleanup needs a trusted deployment and Python."
    fi
    echo "The log, $LOG, was left in place."
    exit 0
fi

[ -x "$TOOL" ] || {
    echo "error: $TOOL not found or not executable." >&2
    exit 1
}
mkdir -p "$(dirname -- "$PLIST")" "$(dirname -- "$LOG")"
gen_plist >"$PLIST"
# launchd refuses to load a LaunchDaemon plist that is group/world-writable or
# not owned by root:wheel (a privilege-safety check). We create it as root in
# system mode, so set ownership/mode explicitly rather than trust the umask.
if [ "$MODE" = "system" ]; then
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"
    # The daemon log contains full paths across every user's home. Create it
    # root-readable only before launchd opens StandardOutPath/StandardErrorPath.
    touch "$LOG"
    chown root:wheel "$LOG"
    chmod 600 "$LOG"
    # Bound that log via newsyslog (rotated archives stay root:wheel 600 -- see
    # gen_newsyslog_conf). /etc/newsyslog.d exists on macOS; mkdir -p keeps this
    # robust. The conf is world-readable 644 like its siblings there -- it is
    # rotation policy, not a secret; only the log it names is 600.
    mkdir -p "$(dirname -- "$NEWSYSLOG_CONF")"
    gen_newsyslog_conf >"$NEWSYSLOG_CONF"
    chown root:wheel "$NEWSYSLOG_CONF"
    chmod 644 "$NEWSYSLOG_CONF"
fi
# Reject a malformed plist before asking launchd to load it.
plutil -lint "$PLIST" >/dev/null || {
    echo "error: generated plist is invalid: $PLIST" >&2
    exit 1
}

# Replace any previous instance, then load. A gui/ bootstrap can fail when run
# outside a GUI login session; in that mode the plist is still in place and will
# load at next login, so report the diagnostic without failing the install. A
# system LaunchDaemon has no GUI-session excuse, so bootstrap failure is fatal.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
rc=0
err=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1) || rc=$?
if [ "$MODE" = "system" ]; then who=root; else who=$(id -un); fi
if [ "$rc" -eq 0 ]; then
    echo "Installed: apfs-dedupe will run daily at 02:00 over $SCOPES_DISPLAY (as $who), when on AC power."
else
    echo "Installed the plist at $PLIST, but launchctl could not load it from here" >&2
    echo "(rc=$rc)${err:+: $err}" >&2
    echo "Load it with: launchctl bootstrap $DOMAIN \"$PLIST\"" >&2
    if [ "$MODE" = "system" ]; then
        exit "$rc"
    fi
fi
echo "Logs: $LOG"
# The hint must survive a change of directory and another shell parse. The
# trailing dot keeps command substitution from trimming newlines in the name.
quoted_installer=$(printf '%s.\n' "$HERE/${0##*/}" | LC_ALL=C sed "s/'/'\\\\''/g")
if [ "$MODE" = "system" ]; then
    echo "      Rotation: newsyslog ($NEWSYSLOG_CONF), size-capped and gzipped."
    printf "Remove with: sudo '%s' --system --uninstall\n" "${quoted_installer%.}"
else
    echo "      Rotation: the daily run caps its own log by size, keeping gzipped archives."
    printf "Remove with: '%s' --uninstall\n" "${quoted_installer%.}"
fi
