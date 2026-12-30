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
#   ./install-daily.sh --system --print           # preview the all-users daemon
#   sudo ./install-daily.sh --system              # all-users daemon; scope defaults to /Users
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
APFS_DEDUPE_BREW_BINS=${APFS_DEDUPE_BREW_BINS:-/opt/homebrew/bin /usr/local/bin}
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
    entry=$1
    while [ "$entry" != / ]; do
        device=$(/usr/bin/stat -f %d "$entry") \
            && { [ "$device" = "$SYSTEM_DEVICE" ] || [ "$device" = "$DATA_DEVICE" ]; } \
            && [ ! -L "$entry" ] \
            && bad=$(/usr/bin/find -P "$entry" -prune \( ! -uid 0 -o -acl -o -perm +022 \) -print) \
            && [ -z "$bad" ] \
            || unsafe_path "$entry" "expected a root-owned startup disk path without symlinks, group/other writes or ACLs" || return 1
        entry=${entry%/*}
        entry=${entry:-/}
    done
)

require_checkout_outside_runtime() (
    # Physical ancestors and inode identity also catch aliases of the runtime.
    directory=$(cd -- "$HERE" && pwd -P) || return 1
    while [ "$directory" != / ]; do
        if [ "$directory" -ef "$RUNTIME" ]; then
            printf 'error: the checkout is at or inside %s.\n' "$RUNTIME" >&2
            echo '       Keep the checkout somewhere else and run again.' >&2
            return 1
        fi
        directory=${directory%/*}
        directory=${directory:-/}
    done
)

check_runtime_parent() {
    SYSTEM_DEVICE=$(startup_device /) && DATA_DEVICE=$(startup_device /System/Volumes/Data) \
        && trusted_path "${RUNTIME%/*}"
}

system_fclones() (
    if [ "${APFS_DEDUPE_FCLONES+x}" ]; then
        candidate=$APFS_DEDUPE_FCLONES
    else
        candidate=
        for dir in $APFS_DEDUPE_BREW_BINS; do
            if [ -f "$dir/fclones" ] && [ -x "$dir/fclones" ]; then
                candidate=$dir/fclones
                break
            fi
        done
    fi
    if [ ! -f "$candidate" ] || [ ! -x "$candidate" ]; then
        printf 'error: fclones not found or not executable at %s.\n' "${APFS_DEDUPE_FCLONES-$APFS_DEDUPE_BREW_BINS}" >&2
        echo '       Install fclones with Homebrew or set APFS_DEDUPE_FCLONES to its path.' >&2
        return 1
    fi
    /usr/bin/readlink -fn -- "$candidate" || {
        printf 'error: cannot resolve fclones at %s.\n' "$candidate" >&2
        return 1
    }
)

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

HERE=$(cd -- "$HERE" && pwd)
if [ "$MODE" = user ]; then
    export PATH="$CALLER_PATH"
fi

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
    RUNTIME="/Library/Application Support/apfs-dedupe"
    require_checkout_outside_runtime || exit 1
    TOOL="$RUNTIME/apfs-dedupe.sh"
    SYSTEM_ENV_XML=$(printf '\n        <key>APFS_DEDUPE_FCLONES</key>\n        <string>%s</string>' \
        "$(xml_escape "$RUNTIME/bin/fclones")")
    DEFAULT_SCOPE="/Users"
    : "${MIN:=1M}"
    WORK_FLAGS_XML=$(printf '        <string>--min</string>\n        <string>%s</string>' "$(xml_escape "$MIN")")
else
    TOOL="$HERE/apfs-dedupe.sh"
    SYSTEM_ENV_XML=""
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

# launchd's default PATH leaves out Homebrew and any other scanner location
# the installing user chose.
job_path() {
    p=""
    for dir in $APFS_DEDUPE_BREW_BINS; do
        p="$p$dir:"
    done
    p="$p$SYSTEM_PATH"
    if scanner=$(command -v fclones 2>/dev/null); then
        dir=$(dirname -- "$scanner")
        case ":$p:" in
            *":$dir:"*) ;;
            *) p="$dir:$p" ;;
        esac
    fi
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

    if [ "$MODE" = system ]; then
        JOB_PATH=$SYSTEM_PATH
        FCLONES_SOURCE=$(system_fclones && printf .) || exit 1
        FCLONES_SOURCE=${FCLONES_SOURCE%.}
        printf 'fclones source: %s\n' "$FCLONES_SOURCE" >&2
    else
        JOB_PATH=$(job_path)
        # Evaluate relative PATH entries from launchd's working directory.
        if ! (cd / && /usr/bin/env -i PATH="$JOB_PATH" /bin/sh -c 'command -v fclones >/dev/null'); then
            echo "error: fclones not found on the scheduled job's PATH ($JOB_PATH)." >&2
            exit 1
        fi
    fi
fi

# A refusal must leave the loaded job and its on-disk plist in agreement.
if [ "$MODE" = system ]; then
    check_runtime_parent || exit 1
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
        <string>$(xml_escape "$JOB_PATH")</string>$LOG_ENV_XML$SYSTEM_ENV_XML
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

service="$DOMAIN/$LABEL"
job_is_absent() {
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
        *:113 | user:112) return 0 ;;
        *) return 1 ;;
    esac
}

wait_for_unload() {
    # bootout can succeed before launchd releases the service label, which
    # would make an immediate bootstrap fail. Allow for launchd's kill timeout.
    seconds_left=30
    until job_is_absent; do
        if [ "$seconds_left" -eq 0 ] || ! /bin/sleep 1; then
            printf 'error: could not unload %s: launchd did not confirm removal after bootout.\n' "$service" >&2
            return 1
        fi
        seconds_left=$((seconds_left - 1))
    done
}

stop_job() {
    if unload_error=$(launchctl bootout "$service" 2>&1); then
        wait_for_unload
    elif ! job_is_absent; then
        printf 'error: could not unload %s: %s\n' "$service" "$unload_error" >&2
        return 1
    fi
}

if [ "$ACTION" = "uninstall" ]; then
    stop_job || exit 1
    rm -f "$PLIST"
    if [ "$MODE" = "system" ]; then
        rm -f "$NEWSYSLOG_CONF"
        rm -rf "$RUNTIME"
        echo "Removed the all-users apfs-dedupe daemon ($LABEL)."
    else
        echo "Removed the daily apfs-dedupe agent ($LABEL)."
    fi
    # fclones' hash cache goes too: the engine's clear-cache removes the files a
    # run clears past 4 GiB, under the same lock, and says what became of it. It
    # finds the cache as a run does, from $HOME; for the daemon, from root's
    # account with HOME empty, since sudo can pass on the caller's HOME.
    if [ "$MODE" = user ]; then
        clear_fclones_cache "$HOME"
    else
        clear_fclones_cache ''
    fi
    echo "The log, $LOG, was left in place."
    exit 0
fi

install_runtime() {
    # A fresh directory keeps stale helpers out.
    rm -rf "$RUNTIME"
    /usr/bin/install -d -o root -g wheel -m 0755 "$RUNTIME" "$RUNTIME/lib" "$RUNTIME/bin"
    /usr/bin/install -o root -g wheel -m 0755 "$HERE/apfs-dedupe.sh" "$RUNTIME/apfs-dedupe.sh"
    /usr/bin/install -o root -g wheel -m 0755 "$ENGINE" "$RUNTIME/lib/apfs-dedupe-engine"
    /usr/bin/install -o root -g wheel -m 0755 "$FCLONES_SOURCE" "$RUNTIME/bin/fclones"
    /usr/bin/install -o root -g wheel -m 0644 "$HERE"/lib/*.sh "$RUNTIME/lib/"
    # install preserves source ACLs and extended attributes. Check the copies
    # for ACL entries that could grant write access despite the explicit mode.
    for installed in "$RUNTIME/apfs-dedupe.sh" "$RUNTIME"/lib/* "$RUNTIME/bin/fclones"; do
        trusted_path "$installed"
    done
    "$RUNTIME/lib/apfs-dedupe-engine" require-apfs "$FIRST_SCOPE"
}

system_install_failed() {
    # bootstrap can fail after contacting launchd. Confirm the job is gone and
    # remove its on-disk description so a later boot cannot load this attempt.
    if stop_job; then
        echo "error: the system install failed; no apfs-dedupe job is loaded." >&2
    else
        echo "error: the system install failed; could not confirm the job is unloaded." >&2
    fi
    rm -f "$PLIST" || echo "error: could not remove the plist: $PLIST" >&2
    rm -rf "$RUNTIME" || echo "error: could not remove the runtime directory: $RUNTIME" >&2
    echo "       Run the install command again." >&2
}

cleanup_install() {
    if [ -n "$STAGED_PLIST" ]; then
        rm -f "$STAGED_PLIST" || echo "error: could not remove the staged plist: $STAGED_PLIST" >&2
    fi
    if [ "$MODE" = system ]; then
        system_install_failed
    fi
}

[ -x "$HERE/apfs-dedupe.sh" ] || {
    echo "error: $HERE/apfs-dedupe.sh not found or not executable." >&2
    exit 1
}
# mv treats a directory target as a container instead of replacing it.
if [ -d "$PLIST" ]; then
    echo "error: cannot replace a plist directory: $PLIST" >&2
    exit 1
fi

if [ "$MODE" = system ]; then
    stop_job || exit 1
fi
STAGED_PLIST=""
# After a set -u abort, macOS /bin/sh can enter the EXIT trap with a stale $?,
# so RUN_COMPLETE keeps an interrupted install from reporting success.
RUN_COMPLETE=0
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; cleanup_install; exit "$_trap_rc"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$MODE" = system ]; then
    rm -f "$PLIST"
    install_runtime
fi

mkdir -p "$(dirname -- "$PLIST")" "$(dirname -- "$LOG")"
# Keep the staging file off launchd's *.plist scan and on the same filesystem
# as the installed plist so publishing it is a rename.
STAGED_PLIST=$(mktemp "$PLIST.XXXXXX")
gen_plist >"$STAGED_PLIST"
if [ "$MODE" = system ]; then
    # launchd refuses a LaunchDaemon plist that is group/world-writable or
    # has an owner other than root:wheel. Set ownership and mode explicitly
    # so loading the job is independent of the installer's umask.
    chown root:wheel "$STAGED_PLIST"
    chmod 644 "$STAGED_PLIST"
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
plutil -lint "$STAGED_PLIST" >/dev/null || {
    echo "error: generated plist is invalid: $PLIST" >&2
    exit 1
}

if [ "$MODE" = user ]; then
    stop_job || exit 1
fi
mv -fh "$STAGED_PLIST" "$PLIST"
STAGED_PLIST=""

# A user bootstrap outside a GUI login can wait for the next login. A
# system bootstrap must succeed before the install is complete.
if err=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then
    trap - EXIT INT TERM
    if [ "$MODE" = system ]; then who=root; else who=$(id -un); fi
    echo "Installed: apfs-dedupe will run daily at 02:00 over $SCOPES_DISPLAY (as $who), when on AC power."
else
    rc=$?
    if [ "$MODE" = "system" ]; then
        printf 'error: launchctl bootstrap failed (rc=%s): %s\n' "$rc" "$err" >&2
        exit "$rc"
    fi
    echo "Installed the plist at $PLIST, but launchctl could not load it from here" >&2
    echo "(rc=$rc)${err:+: $err}" >&2
    echo "Load it with: launchctl bootstrap $DOMAIN \"$PLIST\"" >&2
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
RUN_COMPLETE=1
