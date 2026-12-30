#!/bin/sh
# What the compiled engine's apply checks before its first swap: the macOS
# version, the work directory and its privacy, the lock that keeps a second
# apply out, the writer probe, and the writer scan with the rule that says
# when a scan can be relied on.
#
# A swap displaces a user's file, so these cases guard that an apply refuses
# to start where it could not do that safely: on a release whose clonefile
# follows symlinks, in a work directory someone else could reach, beside
# another apply, or with a scan that does not see a writer. The cases that
# need no injection library require the status, stdout and stderr in full;
# once the checks pass, the apply is of an empty report.
#
# Run by test/test.sh: sh test/test_apply_start.sh ENGINE BUILT, the engine
# under test and the directory holding the built libraries and test helpers.
set -eu

ENGINE=$1
BUILT=$2
WORK=$(mktemp -d /private/tmp/apfsdedupe-start.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    # The bare writer below has no input whose end would end it, so a run
    # that stops before its kill ends it here.
    [ -z "${bare_pid:-}" ] || kill "$bare_pid" 2>/dev/null || true
    chmod -R -N "$WORK" 2>/dev/null || true
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
# As in test/test.sh, a run that stopped short, at an unset variable or a
# signal, exits nonzero after its cleanup.
RUN_COMPLETE=0
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; cleanup; exit "$_trap_rc"' EXIT INT TERM

FAILED=0
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
    printf 'FAIL: %s\n' "$1"
    FAILED=1
}
assert_eq() { # assert_eq LABEL ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

IN="$WORK/in"
OUT="$WORK/out"
ERR="$WORK/err"
STATE="$WORK/state"
mkdir "$STATE"
printf '{"groups":[]}' >"$IN"
PROBE_FAILED="error: the writer probe could not verify open file and writable mapping detection. Refusing to apply because a swap could lose a writer's data."

# engine ARGS...: the engine's apply on $IN, into $OUT and $ERR, status in RC.
engine() {
    RC=0
    "$ENGINE" apply "$@" <"$IN" >"$OUT" 2>"$ERR" || RC=$?
}

# injected LIBS ARGS...: engine ARGS with the libraries LIBS (names in
# test/inject, separated by spaces) loaded, and $STATE as their state.
injected() {
    libs=''
    for lib in $1; do
        libs="$libs${libs:+:}$BUILT/$lib.dylib"
    done
    shift
    RC=0
    DYLD_INSERT_LIBRARIES="$libs" INJECT_STATE="$STATE" "$ENGINE" apply "$@" <"$IN" >"$OUT" \
        2>"$ERR" || RC=$?
}

# outcome LABEL STATUS STDERR STDOUT ARGS...: engine ARGS, which must give
# exactly that status, stderr and stdout. A random probe name in stderr reads
# as .apfsdedupe-NAME.
outcome() {
    label=$1
    want="$2|$3|$4"
    shift 4
    engine "$@"
    assert_eq "$label" \
        "$RC|$(sed 's/\.apfsdedupe-[0-9a-f]\{32\}/.apfsdedupe-NAME/g' "$ERR")|$(cat "$OUT")" "$want"
}
EMPTY_APPLY="reclaimed: 0.0 B allocated (0.0 B logical) across 0 files"

# ---- the macOS version and the options ----

# The apply relies on CLONE_NOFOLLOW_ANY, which clonefile ignores before
# macOS 15, so a version that is older, or cannot be read, refuses. 11 to 14
# have O_NOFOLLOW_ANY but not CLONE_NOFOLLOW_ANY, so they look recent enough
# and must still be refused.
VERSION_ERROR="error: --apply requires macOS 15+ for symlink-safe cloning (CLONE_NOFOLLOW_ANY, absent before macOS 15)."
for case in "10.15|1" "11.0|1" "12.6|1" "13.7|1" "14.7.1|1" "15|2" "15.0|2" "15.4.1|2" "26.1|2" \
    "abc|1" "15a|1" "|1"; do
    printf 'kern.osproductversion=%s\n' "${case%|*}" >"$STATE/sysctl"
    injected sysctl --apply --work-dir "$WORK/v"
    if [ "${case#*|}" = 1 ]; then
        assert_eq "version: '${case%|*}' is refused" "$RC:$(cat "$ERR")" "1:$VERSION_ERROR"
    else
        assert_eq "version: '${case%|*}' is accepted" "$RC:$(cat "$ERR")" "0:"
    fi
done
printf 'kern.osproductversion=14.7\n' >"$STATE/sysctl"
injected sysctl
assert_eq "version: a dry-run does not ask" "$RC:$(cat "$OUT")" \
    "0:would reclaim: 0.0 B allocated (0.0 B logical) across 0 files"
injected sysctl --apply
assert_eq "version: it is checked before the work directory is asked for" "$RC:$(cat "$ERR")" \
    "1:$VERSION_ERROR"
rm "$STATE/sysctl"
outcome "options: --apply without --work-dir is refused" 1 "error: --apply requires --work-dir." "" \
    --apply

# ---- the work directory ----

d="$WORK/wd"
mkdir "$d"
outcome "work dir: made when missing, and the empty report applied" 0 "" "$EMPTY_APPLY" \
    --apply --work-dir "$d/new"
assert_eq "work dir: a missing one is made private, and left empty after the probe" \
    "$(stat -f '%Lp' "$d/new"):$(find "$d/new" -mindepth 1 | wc -l | tr -d ' ')" "700:0"
outcome "work dir: a missing parent is named" 1 \
    "error: cannot use work directory $d/no/such: [Errno 2] No such file or directory: '$d/no/such'" "" \
    --apply --work-dir "$d/no/such"
outcome "work dir: an empty path is refused" 1 \
    "error: cannot use work directory : [Errno 2] No such file or directory: ''" "" \
    --apply --work-dir ""
printf 'x' >"$d/file"
outcome "work dir: a file is not a directory" 1 \
    "error: cannot use work directory $d/file: [Errno 20] Not a directory: '$d/file'" "" \
    --apply --work-dir "$d/file"
mkdir -m 700 "$d/real"
ln -s real "$d/link"
outcome "work dir: a symlink is refused" 1 \
    "error: cannot use work directory $d/link: [Errno 62] Too many levels of symbolic links: '$d/link'" "" \
    --apply --work-dir "$d/link"
outcome "work dir: one under a symlinked directory is refused" 1 \
    "error: cannot use work directory $d/link/../real: [Errno 62] Too many levels of symbolic links: '$d/link/../real'" \
    "" --apply --work-dir "$d/link/../real"
# A work directory that does not exist yet, under a symlinked directory: the
# run refuses before it makes anything, at the link's target or anywhere.
outcome "work dir: a new one under a symlinked directory is refused" 1 \
    "error: cannot use work directory $d/link/new: [Errno 62] Too many levels of symbolic links: '$d/link/new'" \
    "" --apply --work-dir "$d/link/new"
assert_eq "work dir: a new one under a symlinked directory is not made at the link's target" \
    "$(ls -A "$d/real")" ""
mkdir -m 750 "$d/shared"
outcome "work dir: one others can reach is refused" 1 \
    "error: cannot use work directory $d/shared: [Errno 1] work directory is not private to this user: '$d/shared'" "" \
    --apply --work-dir "$d/shared"
mkdir -m 700 "$d/acl"
chmod +a "everyone allow list" "$d/acl"
outcome "work dir: one with an ACL entry is refused" 1 \
    "error: cannot use work directory $d/acl: [Errno 1] work directory has ACL entries, which can open it to other users; inspect this directory's ACL (ls -led) and have it corrected, then run again: '$d/acl'" "" \
    --apply --work-dir "$d/acl"
# shellcheck disable=SC2010  # ls -le is what shows an ACL
assert_eq "work dir: one with an ACL entry is left as it is" \
    "$(ls -led "$d/acl" | grep -c 'allow list')" 1
# An ACL inherited from the parent when the directory is made is an ACL too.
mkdir -m 700 "$d/inherits"
chmod +a "everyone allow list,add_file,directory_inherit" "$d/inherits"
outcome "work dir: one made under an inheritable ACL is refused" 1 \
    "error: cannot use work directory $d/inherits/new: [Errno 1] work directory has ACL entries, which can open it to other users; inspect this directory's ACL (ls -led) and have it corrected, then run again: '$d/inherits/new'" "" \
    --apply --work-dir "$d/inherits/new"
# One whose ACL this user may not read cannot be shown to be private.
mkdir -m 700 "$d/unreadable"
chmod +a "user:$(id -un) deny readsecurity" "$d/unreadable"
outcome "work dir: one whose ACL cannot be read is refused with the read's error" 1 \
    "error: cannot use work directory $d/unreadable: [Errno 13] Permission denied" "" \
    --apply --work-dir "$d/unreadable"
chmod -N "$d/unreadable"
# Owned by another user, which only root could make for real.
mkdir -m 700 "$d/theirs"
echo 0 >"$STATE/euid"
injected procs --apply --work-dir "$d/theirs"
assert_eq "work dir: one owned by another user is refused" "$RC:$(cat "$ERR")" \
    "1:error: cannot use work directory $d/theirs: [Errno 1] work directory is not private to this user: '$d/theirs'"
rm "$STATE/euid"

# The owner, mode and ACL are read as one record, and a record that does not
# hold them whole is refused. le32 N: N as four bytes, little-endian, in hex.
le32() { printf '%02x%02x%02x%02x' $(($1 & 255)) $(($1 >> 8 & 255)) $(($1 >> 16 & 255)) $(($1 >> 24 & 255)); }
uid=$(id -u)
NEEDED=$((0x80000000 | 0x8000 | 0x20000))
SECURITY=0x400000
MAGIC=$((0x012CC16D))
# record FILLED RETURNED OWNER MODE [OFFSET LENGTH MAGIC COUNT]
record() {
    r="$(le32 "$1")$(le32 "$2")$(le32 0)$(le32 0)$(le32 0)$(le32 0)$(le32 "$3")$(le32 "$4")"
    if [ $# -gt 4 ]; then
        r="$r$(le32 "$5")$(le32 "$6")$(le32 "$7")"
        i=0
        while [ "$i" -lt 8 ]; do
            r="$r$(le32 0)"
            i=$((i + 1))
        done
        r="$r$(le32 "$8")$(le32 0)"
    fi
    printf '%s\n' "$r" >"$STATE/getattrlist-reply"
}
mkdir -m 700 "$d/record"
# shellcheck disable=SC2089,SC2090  # the expected lines hold quotes, as the engine writes them
NOT_WHOLE="error: cannot use work directory $d/record: [Errno 1] cannot read the work directory's owner, mode and ACL as a whole: '$d/record'"
NOT_PRIVATE="error: cannot use work directory $d/record: [Errno 1] work directory is not private to this user: '$d/record'"
HAS_ACL="error: cannot use work directory $d/record: [Errno 1] work directory has ACL entries, which can open it to other users; inspect this directory's ACL (ls -led) and have it corrected, then run again: '$d/record'"
S=$((NEEDED | SECURITY))
for case in \
    "31 $NEEDED $uid 448|$NOT_WHOLE|shorter than its fixed part" \
    "4097 $NEEDED $uid 448|$NOT_WHOLE|longer than the buffer" \
    "32 $((NEEDED & ~0x20000)) $uid 448|$NOT_WHOLE|without the mode" \
    "32 $NEEDED $uid 448||without a security record, private" \
    "32 $NEEDED $uid 456|$NOT_PRIVATE|with group access" \
    "32 $NEEDED $((uid + 1)) 448|$NOT_PRIVATE|with another owner" \
    "39 $S $uid 448 8 44 $MAGIC 0|$NOT_WHOLE|too short for the record's reference" \
    "84 $S $uid 448 7 44 $MAGIC 0|$NOT_WHOLE|with the record starting inside the fixed part" \
    "84 $S $uid 448 8 43 $MAGIC 0|$NOT_WHOLE|with a record shorter than its header" \
    "83 $S $uid 448 8 44 $MAGIC 0|$NOT_WHOLE|with a record running past what was filled" \
    "84 $S $uid 448 8 44 $MAGIC 0||with no ACL entries" \
    "84 $S $uid 448 8 44 $MAGIC 4294967295||marked as having no ACL" \
    "84 $S $uid 448 8 44 $MAGIC 1|$HAS_ACL|with one ACL entry" \
    "84 $S $uid 448 8 44 1 0|$HAS_ACL|with another magic number" \
    "84 $S $((uid + 1)) 448 8 44 1 0|$NOT_PRIVATE|of another owner and with an ACL"; do
    # shellcheck disable=SC2086,SC2090  # the record's fields, one word each
    record ${case%%|*}
    rest=${case#*|}
    injected files --apply --work-dir "$d/record"
    want_rc=1
    [ -n "${rest%|*}" ] || want_rc=0
    assert_eq "privacy record: ${rest#*|}" "$RC:$(tail -n1 "$ERR")" "$want_rc:${rest%|*}"
done
rm "$STATE/getattrlist-reply"

# ---- the lock ----

# Another run holds the work directory: this one does nothing, and says so,
# with status 75 for the wrapper and 0 otherwise.
mkdir -m 700 "$d/busy"
mkfifo "$WORK/hold.in" "$WORK/hold.out"
"$BUILT/lock" "$d/busy" <"$WORK/hold.in" >"$WORK/hold.out" &
holder=$!
exec 3>"$WORK/hold.in"
read -r _ <"$WORK/hold.out"
BUSY="note: another apfs-dedupe run is applying in this scope (it holds $d/busy); this run did nothing."
outcome "lock: held by another run, this one does nothing and exits 0" 0 "$BUSY" "" \
    --apply --work-dir "$d/busy"
outcome "lock: held by another run, --report-busy exits 75" 75 "$BUSY" "" \
    --apply --work-dir "$d/busy" --report-busy
exec 3>&-
wait "$holder"
echo 77 >"$STATE/flock-errno"
injected files --apply --work-dir "$d/busy"
assert_eq "lock: a failure that is not another run's lock is an error" "$RC:$(cat "$ERR")" \
    "1:error: cannot use work directory $d/busy: [Errno 77] No locks available"
rm "$STATE/flock-errno"

# ---- the probe ----

mkdir -m 700 "$d/probe"
# A probe file that cannot be made is named.
chmod 500 "$d/probe"
outcome "probe: the file it could not make is named" 1 \
    "error: cannot use work directory $d/probe: [Errno 13] Permission denied: '.apfsdedupe-NAME'" "" \
    --apply --work-dir "$d/probe"
chmod 700 "$d/probe"
# A scan that cannot see the probe's writer refuses the apply, and the probe
# leaves nothing behind either way.
for case in "list-errno 12|the process list fails" "maps-errno 1|memory maps cannot be read"; do
    echo "${case#* }" | sed 's/|.*//' >"$STATE/${case%% *}"
    injected procs --apply --work-dir "$d/probe"
    assert_eq "probe: refuses when ${case#*|}, and leaves nothing" \
        "$RC:$(cat "$ERR"):$(find "$d/probe" -mindepth 1 | wc -l | tr -d ' ')" "1:$PROBE_FAILED:0"
    rm "$STATE/${case%% *}"
done
# Lists longer than their buffers are read again into larger ones; a list
# call that reports more than its buffer holds is one that filled it.
echo 1048576 >"$STATE/full-below"
injected procs --apply --work-dir "$d/probe"
assert_eq "probe: passes when every list has to be read again" "$RC:$(cat "$ERR")" "0:"
rm "$STATE/full-below"

# ---- what an earlier run left ----

printf 'old' >"$d/probe/left"
outcome "leftovers: counted and noted" 0 \
    "note: 1 file(s) in $d/probe were left by an interrupted run or a warning, or belong to a run still in progress. They are not deleted automatically: once no apfs-dedupe run is using this directory, check them, then remove them. A process that was writing one may still hold it open and write more, so leave such a file until that process has released it (lsof on the file is one way to look for holders)." \
    "$EMPTY_APPLY" --apply --work-dir "$d/probe"
assert_eq "leftovers: kept" "$(cat "$d/probe/left")" old
echo 5 >"$STATE/readdir-errno"
injected files --apply --work-dir "$d/probe"
assert_eq "leftovers: a listing that fails is an error" "$RC:$(cat "$ERR")" \
    "1:error: cannot use work directory $d/probe: [Errno 5] Input/output error"
rm "$STATE/readdir-errno"

# ---- the writer scan, and when it can be relied on ----

# Three processes: one holding a file open for writing, one with a file
# mapped writable and no descriptor, and one holding a file open only for
# reading, which a scan must not count as a writer.
s="$WORK/scan"
mkdir "$s"
printf 'held' >"$s/held"
printf 'mapped' >"$s/mapped"
printf 'read' >"$s/read"
for m in hold map idle; do mkfifo "$s/$m.in" "$s/$m.out"; done
"$BUILT/writer" hold "$s/held" <"$s/hold.in" >"$s/hold.out" &
hold_pid=$!
"$BUILT/writer" map "$s/mapped" <"$s/map.in" >"$s/map.out" &
map_pid=$!
"$BUILT/writer" read "$s/read" <"$s/idle.in" >"$s/idle.out" &
idle_pid=$!
exec 4>"$s/hold.in" 5>"$s/map.in" 6>"$s/idle.in"
read -r _ <"$s/hold.out"
read -r _ <"$s/map.out"
read -r _ <"$s/idle.out"
held="file $(stat -f '%d %i' "$s/held")"
mapped="file $(stat -f '%d %i' "$s/mapped")"
read_only="file $(stat -f '%d %i' "$s/read")"

# scan LIBS ARGS...: the scan helper with LIBS loaded, into $OUT.
scan() {
    libs=''
    for lib in $1; do
        libs="$libs${libs:+:}$BUILT/$lib.dylib"
    done
    shift
    DYLD_INSERT_LIBRARIES="$libs" INJECT_STATE="$STATE" "$BUILT/writers" "$@" >"$OUT"
}
# finds: which of the writers' files and blind spots the last scan found.
finds() {
    printf '%s held=%s mapped=%s read=%s idle-blind=%s' "$(head -n1 "$OUT")" \
        "$(grep -cx "$held" "$OUT" || true)" "$(grep -cx "$mapped" "$OUT" || true)" \
        "$(grep -cx "$read_only" "$OUT" || true)" \
        "$(grep -c "^blind $idle_pid " "$OUT" || true)"
}
scan "" --maps
assert_eq "scan: with maps, the held file and the mapped file" "$(finds)" \
    "reliable held=1 mapped=1 read=0 idle-blind=0"
scan ""
assert_eq "scan: descriptors alone see the held file and not the mapped one" "$(finds)" \
    "reliable held=1 mapped=0 read=0 idle-blind=0"
echo 1048576 >"$STATE/full-below"
scan procs --maps
assert_eq "scan: lists read again into larger buffers lose nothing" "$(finds)" \
    "reliable held=1 mapped=1 read=0 idle-blind=0"
rm "$STATE/full-below"

echo 12 >"$STATE/list-errno"
scan procs --maps
assert_eq "scan: a failed process list reads no process and cannot be relied on" "$(cat "$OUT")" \
    "unreliable
blind 0 the process list: could not list processes: Cannot allocate memory"
rm "$STATE/list-errno"

# Without root, a process the scan cannot read is accepted, and named.
echo "$idle_pid" >"$STATE/blind-pid"
scan procs --maps
assert_eq "scan: without root, an unreadable process is named and accepted" \
    "$(finds)|$(grep "^blind $idle_pid " "$OUT")" \
    "reliable held=1 mapped=1 read=0 idle-blind=1|blind $idle_pid writer: Operation not permitted"
# Root reads every process, so one it cannot read means the scan is not to be
# relied on; one that reads them all is.
echo 0 >"$STATE/euid"
touch "$STATE/as-root"
scan procs --maps
assert_eq "scan: as root, an unreadable process makes the scan unreliable" "$(finds)" \
    "unreliable held=1 mapped=1 read=0 idle-blind=1"
rm "$STATE/blind-pid"
scan procs --maps
assert_eq "scan: as root, with every process read, the scan is reliable" \
    "$(finds) blind=$(grep -c '^blind' "$OUT" || true)" \
    "reliable held=1 mapped=1 read=0 idle-blind=0 blind=0"
rm "$STATE/euid" "$STATE/as-root"
echo 1 >"$STATE/maps-errno"
scan procs --maps
assert_eq "scan: a memory map that cannot be read is a blind spot naming why" \
    "$(finds)|$(grep "^blind $idle_pid " "$OUT")" \
    "reliable held=1 mapped=0 read=0 idle-blind=1|blind $idle_pid writer: cannot read its memory map: Operation not permitted"
rm "$STATE/maps-errno"
exec 4>&- 5>&- 6>&-
wait "$hold_pid" "$map_pid" "$idle_pid"

# A process can close every descriptor and go on writing through a mapping;
# its descriptor list is empty with no error, and its map is still walked.
printf 'bare' >"$s/bare"
mkfifo "$s/bare.out"
"$BUILT/writer" bare "$s/bare" </dev/null >"$s/bare.out" 2>/dev/null &
bare_pid=$!
# The end of its output is its last descriptor closing.
cat "$s/bare.out" >/dev/null
scan "" --maps
assert_eq "scan: a mapping is found in a process with no descriptors" \
    "$(lsof -a -p "$bare_pid" -d 0-65535 -F f 2>/dev/null | grep -c '^f'):$(grep -cx "file $(stat -f '%d %i' "$s/bare")" "$OUT")" \
    "0:1"
kill "$bare_pid"
wait "$bare_pid" || true
bare_pid=""
# Without root, the scan cannot read other users' processes, and names each.
scan ""
blind=$(grep -c '^blind ' "$OUT" || true)
named=$(grep -cE '^blind [1-9][0-9]* .+: .+' "$OUT" || true)
if [ "$(id -u)" = 0 ]; then
    assert_eq "scan: as root, a real scan reads every process" "$blind" "0"
else
    assert_eq "scan: without root, a real scan has blind spots, each with a pid, name and reason" \
        "$([ "$blind" -gt 0 ] && echo some):$named" "some:$blind"
fi

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
