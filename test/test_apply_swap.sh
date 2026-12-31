#!/bin/sh
# What the compiled engine's apply does from its first swap to the end of a
# run, in the cases that need a library from test/inject: a call that fails
# at each step of one swap and of its settlement, writers that arrive at each
# moment a swap has, scans that cannot be relied on, and the bounds of a
# batch. test_apply_trees.sh covers the cases that need no injection.
#
# A swap displaces a user's file, so each case guards a way it could lose
# what the file held: a failure that leaves the duplicate changed or a file
# of the run's beside it, a writer whose write lands in a file the run then
# deletes, a scan that missed a writer and still let a swap stand, or a
# batch that waits past its bounds holding swaps unsettled.
#
# Run by test/test.sh: sh test/test_apply_swap.sh ENGINE BUILT, the engine
# under test and the directory holding the built libraries and test helpers.
# shellcheck disable=SC2016  # hook lines carry the hook's own $1..$4, unexpanded
set -eu

ENGINE=$1
BUILT=$2
WORK=$(mktemp -d /private/tmp/apfsdedupe-swap.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    exec 7>&- 2>/dev/null || true
    chflags -R nouchg "$WORK" 2>/dev/null || true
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

# Fixed bytes with no X in them and no NEW at the start, so that every write
# a case makes, an X or NEW over the first or last bytes or after them,
# changes the file it lands in.
yes 'the duplicates of the swap cases' | head -c 5000 >"$WORK/content"
printf 'NEW' >"$WORK/new"
# The engine's bound in the cases where code that regressed could wait for
# ever (the alarm file, inject.h): a healthy run takes milliseconds, so this
# decides only how long such a regression takes to fail its case.
BOUND=60

# fresh [DUP...]: a new run directory $R: the tree $T holding the canonical a
# and the duplicates DUP (b by default), each a copy of a, with metadata of
# its own the swap must carry over; the report on them in $IN; an empty state
# directory $STATE; the work directory $W, not made yet. Each duplicate's
# snapshot line, less its storage, is kept in $R/before.DUP.
RUN=0
fresh() {
    RUN=$((RUN + 1))
    R="$WORK/run$RUN"
    T="$R/tree"
    W="$R/work"
    STATE="$R/state"
    IN="$R/in"
    OUT="$R/out"
    ERR="$R/err"
    mkdir -p "$T" "$STATE"
    cat "$WORK/content" >"$T/a"
    [ $# -gt 0 ] || set -- b
    files="\"$T/a\""
    for d in "$@"; do
        cat "$WORK/content" >"$T/$d"
        chmod 640 "$T/$d"
        xattr -w user.note "the duplicate's own" "$T/$d"
        chflags hidden "$T/$d"
        chmod +a "everyone allow read" "$T/$d"
        touch -t 202401020304.05 "$T/$d"
        files="$files,\"$T/$d\""
    done
    printf '{"groups":[{"files":[%s]}]}' "$files" >"$IN"
    for d in "$@"; do
        meta "$d" >"$R/before.$d"
    done
}

# meta DUP: DUP's snapshot line in $T, less which files share its storage.
meta() { "$BUILT/snapshot" "$T" | grep "^'$1' " | sed 's/ share=.*//'; }

# injected LIBS ARGS...: the engine's apply --apply --verbose on $IN with the
# libraries LIBS (names in test/inject, separated by spaces) loaded and $STATE
# as their state, into $OUT and $ERR, status in RC. The streams are then
# written with $R as R, each random work-file name as NAME, and without the
# lines that change between runs: the inspection line, and the note on the
# processes a run without root could not read.
injected() {
    libs=''
    for lib in $1; do
        libs="$libs${libs:+:}$BUILT/$lib.dylib"
    done
    shift
    RC=0
    DYLD_INSERT_LIBRARIES="$libs" INJECT_STATE="$STATE" "$ENGINE" apply --apply --verbose \
        --work-dir "$W" "$@" <"$IN" >"$OUT.raw" 2>"$ERR.raw" || RC=$?
    for stream in "$OUT" "$ERR"; do
        sed -e "s|$R|R|g" -e 's/\.apfsdedupe-[0-9a-f]\{32\}/.apfsdedupe-NAME/g' "$stream.raw" \
            | grep -v -e '^checking [0-9]* files' -e '^note: not running as root' \
                -e '^      A file one of them' >"$stream" || true
    done
}

# names DIR: the names in DIR, one line, in order.
# shellcheck disable=SC2012  # every name is the test's or the run's own, plain ASCII
names() { ls -A "$1" | tr '\n' ' ' | sed 's/ $//'; }

# work_files: the names in $W.
work_files() { names "$W"; }

# swapped_from FILE INO: "swapped" if FILE is there with an inode other than
# INO, "same" if with INO, "gone" if it cannot be read: a file that is gone
# must not read as swapped for having no inode to match.
swapped_from() {
    _ino=$(stat -f %i "$1" 2>/dev/null) || {
        echo gone
        return
    }
    if [ "$_ino" = "$2" ]; then echo same; else echo swapped; fi
}

# kept_named LABEL: the one file in $W is the one the warning names.
kept_named() {
    named=$(grep '^warning: ' "$ERR.raw" | grep -o '\.apfsdedupe-[0-9a-f]\{32\}' | head -n 1)
    assert_eq "$1: the warning names the file left in the work directory" "$named" "$(work_files)"
}

# ---- a failure at each step of one swap and of its settlement ----

# The fault hook: each line of the state file fail-at, "FUNCTION PATTERN K
# ERRNO", fails the Kth call of FUNCTION whose NAME (inject.h) matches the
# shell pattern PATTERN, with ERRNO; seen.LINE counts those calls.
cat >"$WORK/fault-hook" <<'EOF'
line=0
while read -r fn pattern k err; do
    line=$((line + 1))
    [ "$2" = "$fn" ] || continue
    case $4 in
    $pattern) ;;
    *) continue ;;
    esac
    if [ "$1" = before ]; then
        n=$(($(cat "$INJECT_STATE/seen.$line" 2>/dev/null || echo 0) + 1))
        echo "$n" >"$INJECT_STATE/seen.$line"
        if [ "$n" = "$k" ]; then echo "$err" >"$INJECT_STATE/$fn-errno"; fi
    else
        rm -f "$INJECT_STATE/$fn-errno"
    fi
done <"$INJECT_STATE/fail-at"
exit 0
EOF

# fault LABEL WORK DUP_STATE EXPECTED FAULT...: a run on a fresh tree with
# each FAULT ("FUNCTION PATTERN K ERRNO") made. Then: every fault was reached;
# stderr is EXPECTED; the tree holds a and b only; b's bytes are a's and its
# metadata what it was before the run; and $W holds WORK files, the one a
# warning names if there is one. The calls each case counts are listed in
# the order the engine makes them, in swap.c.
fault() {
    label=$1
    want_work=$2
    want_err=$3
    shift 3
    fresh
    cp "$WORK/fault-hook" "$STATE/hook"
    : >"$STATE/fail-at"
    for f in "$@"; do
        echo "$f" >>"$STATE/fail-at"
        echo "${f%% *}" >>"$STATE/hook-on"
    done
    injected files
    line=0
    reached=yes
    for f in "$@"; do
        line=$((line + 1))
        k=${f#* * }
        k=${k%% *}
        [ "$(cat "$STATE/seen.$line" 2>/dev/null || echo 0)" -ge "$k" ] || reached=no
    done
    assert_eq "fault: $label: the call was made, and failed" "$reached" yes
    assert_eq "fault: $label: the status and stderr expected" "$RC:$(cat "$ERR")" "$want_err"
    assert_eq "fault: $label: the duplicate's bytes and metadata are as they were, alone beside a" \
        "$(names "$T") $(cmp -s "$T/a" "$T/b" && echo same):$(meta b)" \
        "a b same:$(cat "$R/before.b")"
    assert_eq "fault: $label: the work directory holds what the run says" \
        "$(work_files | wc -w | tr -d ' ')" "$want_work"
    if [ "$want_work" = 1 ]; then kept_named "fault: $label"; fi
}

EIO_B="skip R/tree/b: [Errno 5] Input/output error"
# The probe opens and removes two work files of its own, which come first in
# those calls' counts on work files. The duplicate b's calls by descriptor
# count its inspection's open and fstat first.
fault "opening the duplicate to look at it again" 0 "0:$EIO_B: 'b'" \
    "openat b 1 5"
fault "its flags" 0 "0:$EIO_B" "fstat */tree/b 2 5"
fault "its ACL" 0 "0:$EIO_B" "acl_get_fd_np */tree/b 1 5"
fault "opening the canonical" 0 "0:$EIO_B: 'R/tree/a'" "open */tree/a 2 5"
fault "the canonical's flags" 0 "0:$EIO_B" "fstat */tree/a 2 5"
fault "the clone" 0 "0:$EIO_B" "fclonefileat * 1 5"
fault "opening the duplicate" 0 "0:$EIO_B: 'b'" "openat b 2 5"
fault "opening the clone" 0 "0:$EIO_B: '.apfsdedupe-NAME'" "openat .apfsdedupe-* 3 5"
fault "the duplicate's identity" 0 "0:$EIO_B" "fstat */tree/b 3 5"
fault "the duplicate's id" 0 "0:$EIO_B" "fstat */tree/b 4 5"
fault "the byte compare" 0 "0:$EIO_B" "read */tree/b 1 5"
fault "the last protection check" 0 "0:$EIO_B" "acl_get_fd_np */tree/b 2 5"
fault "the metadata copy" 0 "0:$EIO_B" "fcopyfile * 1 5"
fault "reading the creation time" 0 "0:$EIO_B" "fgetattrlist */tree/b 1 5"
# The library counts only sets of the creation time alone (see its header),
# so the engine's set on the clone is the first.
fault "setting the creation time, refused" 0 \
    "0:skip R/tree/b: [Errno 13] cannot set the creation time: Permission denied; left as it is" \
    "fsetattrlist */.apfsdedupe-* 1 13"
# A refusal is the ACL case, counted as protected since Full Disk Access is no
# remedy for it; any other failure keeps its ordinary count rather than pass
# for a protection.
assert_eq "fault: setting the creation time, refused: counted as protected" \
    "$(sed -n '/^skipped:/,$p' "$OUT")" "skipped: 1 files
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)"
fault "setting the creation time" 0 \
    "0:skip R/tree/b: [Errno 5] cannot set the creation time: Input/output error" \
    "fsetattrlist */.apfsdedupe-* 1 5"
assert_eq "fault: setting the creation time: counted as not examined, not as protected" \
    "$(sed -n '/^skipped:/,$p' "$OUT")" "skipped: 1 files
  1  could not be examined"
# fcopyfile reports success when it could not set the clone's owner or
# group, as without root for a duplicate of another owner, or in a group the
# user is not in. Here the duplicate is in another of the user's groups and
# both calls that set them fail: the clone would be swapped in with the work
# directory's group, so the duplicate is left as it is, counted as protected.
fresh
grp=$(id -Gn | tr ' ' '\n' | grep -vxF "$(stat -f %Sg "$R")" | head -n 1)
chgrp "$grp" "$T/b"
ino=$(stat -f %i "$T/b")
echo 1 >"$STATE/fchown-errno"
echo 1 >"$STATE/fchmodx_np-errno"
injected files
assert_eq "fault: the clone's group not set: counted as protected, and the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f '%i %Sg' "$T/b"):$(work_files):$(sed -n '/^skipped:/,$p' "$OUT")" \
    "0:skip R/tree/b: its owner, group or mode could not be given to its clone (an apply run as root can); left as it is:$ino $grp::skipped: 1 files
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)"

# The same for the owner: the library reports another account as the
# duplicate's owner, which only root could make for real. fcopyfile reads
# the owner by a call the library does not replace, so it gives the clone
# the real one, in a run as root too, and no failure need be injected.
fresh
ino=$(stat -f %i "$T/b")
echo "$T/b" >"$STATE/theirs"
injected files
assert_eq "fault: the clone's owner not set: counted as protected, and the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(work_files):$(sed -n '/^skipped:/,$p' "$OUT")" \
    "0:skip R/tree/b: its owner, group or mode could not be given to its clone (an apply run as root can); left as it is:$ino::skipped: 1 files
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)"

# The same for the mode: a duplicate whose mode is not its canonical's, with
# the calls fcopyfile sets a mode through, fchmod and fchmodx_np, failing.
fresh
chmod 600 "$T/b"
chmod 644 "$T/a"
ino=$(stat -f %i "$T/b")
echo 1 >"$STATE/fchmod-errno"
echo 1 >"$STATE/fchmodx_np-errno"
injected files
assert_eq "fault: the clone's mode not set: counted as protected, and the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f '%i %Lp' "$T/b"):$(work_files)" \
    "0:skip R/tree/b: its owner, group or mode could not be given to its clone (an apply run as root can); left as it is:$ino 600:"

# The duplicate's ACL is set on the clone whole after the metadata copy,
# which carries only the entries not marked inherited. With that write
# failing, the clone's ACL read back has the duplicate's own entry but not
# the one marked inherited, so the duplicate is left as it is, counted as
# protected.
fresh
chmod +ai "everyone allow write" "$T/b"
ino=$(stat -f %i "$T/b")
echo 1 >"$STATE/acl_set_fd_np-errno"
injected files
# shellcheck disable=SC2012  # ls -le is how the shell reads a file's ACL
assert_eq "fault: the clone's ACL not set: counted as protected, and the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(ls -le "$T/b" | sed 1d | tr '\n' ';'):$(work_files)" \
    "0:skip R/tree/b: its ACL could not be given to its clone; left as it is:$ino: 0: group:everyone allow read; 1: group:everyone inherited allow write;:"

# The duplicate's quarantine record is set on the clone after the metadata
# copy; the library counts only quarantine sets (see its header), so this is
# the first. With that set failing, the swap is not made and the duplicate
# keeps its record.
fresh
qrec='0081;65000000;Safari;11111111-1111-1111-1111-111111111111'
xattr -w com.apple.quarantine "$qrec" "$T/b"
ino=$(stat -f %i "$T/b")
cp "$WORK/fault-hook" "$STATE/hook"
echo "fsetxattr */.apfsdedupe-* 1 5" >"$STATE/fail-at"
echo fsetxattr >"$STATE/hook-on"
injected files
assert_eq "fault: setting the clone's quarantine record: the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(xattr -p com.apple.quarantine "$T/b"):$(work_files)" \
    "0:skip R/tree/b: [Errno 5] cannot set the quarantine attribute: Input/output error:$ino:$qrec:"
# The same for a duplicate without owner-write: its clone is given
# owner-write for the set, so the set that fails leaves a clone of mode 600,
# neither file's, which is removed with the duplicate left as it is.
fresh
xattr -w com.apple.quarantine "$qrec" "$T/b"
chmod 400 "$T/b"
ino=$(stat -f %i "$T/b")
cp "$WORK/fault-hook" "$STATE/hook"
echo "fsetxattr */.apfsdedupe-* 1 5" >"$STATE/fail-at"
echo fsetxattr >"$STATE/hook-on"
injected files
assert_eq "fault: setting the quarantine record on a clone lent owner-write: the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f %i:%Lp "$T/b"):$(xattr -p com.apple.quarantine "$T/b"):$(work_files)" \
    "0:skip R/tree/b: [Errno 5] cannot set the quarantine attribute: Input/output error:$ino:400:$qrec:"

# An empty record that grows between the engine's size query and its read:
# the read, never of capacity 0, which would be a second size query, fails
# for want of room, and the duplicate is left as it is. The library takes
# only that size query (see its header), so the hook runs after the engine's,
# and a second one, a system library's, would show in the count.
fresh
xattr -w com.apple.quarantine "" "$T/b"
ino=$(stat -f %i "$T/b")
cat >"$STATE/hook" <<EOF
[ "\$1" = after ] || exit 0
echo "\$3" >>"$R/queries"
[ "\$3" = 1 ] && xattr -w com.apple.quarantine "$qrec" "$T/b"
exit 0
EOF
echo fgetxattr >"$STATE/hook-on"
injected files
assert_eq "fault: a quarantine record that grows before it is read: the duplicate left as it is" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(xattr -p com.apple.quarantine "$T/b"):$(work_files):$(cat "$R/queries")" \
    "0:skip R/tree/b: [Errno 34] Result too large:$ino:$qrec::1"

# The swap goes by the flags of the clone it made, not the inspection's: here
# the library tells the inspection a compressed canonical is plain, so only
# the swap's own check, on the clone, leaves its duplicate as it is
# (test_apply_trees.sh has the pairs).
# shellcheck source=test/compressed.sh
. "$(dirname "$0")/compressed.sh"
mkdir -p "$WORK/compressed"
compressed_files "$WORK/compressed" >"$WORK/compressed/files"
zsource=$(head -n 1 "$WORK/compressed/files")
# built NAME...: the flags the files were built with, read before the
# engine runs.
built() { for f in "$@"; do if compressed "$T/$f"; then printf /compressed; else printf /plain; fi; done; }
if [ -n "$zsource" ]; then
    fresh
    rm "$T/a" "$T/b"
    cp -c "$zsource" "$T/a"
    cp -c "$zsource" "$T/b"
    flags=$(built a b)
    ino=$(stat -f %i "$T/b")
    echo "$T/a" >"$STATE/plain"
    injected files
    assert_eq "compressed: the swap leaves a duplicate of a compressed canonical, whatever the inspection read" \
        "$flags:$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(work_files)" \
        "/compressed/compressed:0:skip R/tree/b: its canonical is compressed; left as it is:$ino:"
    # The same for a plain duplicate, the pair whose clone, given the
    # duplicate's flags, would read as empty: the check goes by the clone
    # alone, whatever the duplicate's flags.
    fresh
    rm "$T/a" "$T/b"
    cp -c "$zsource" "$T/a"
    cat "$zsource" >"$T/b"
    flags=$(built a b)
    ino=$(stat -f %i "$T/b")
    echo "$T/a" >"$STATE/plain"
    injected files
    assert_eq "compressed: the swap leaves a plain duplicate of a compressed canonical, whatever the inspection read" \
        "$flags:$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(built b):$(cmp -s "$zsource" "$T/b" && echo same):$(work_files):$(grep -c '^reclaimed: .* across 0 files$' "$OUT")" \
        "/compressed/plain:0:skip R/tree/b: its canonical is compressed; left as it is:$ino:/plain:same::1"
else
    fail "compressed: the swap leaves a duplicate of a compressed canonical, whatever the inspection read (no compressed file could be made or found)"
    fail "compressed: the swap leaves a plain duplicate of a compressed canonical, whatever the inspection read (no compressed file could be made or found)"
fi

fault "the exchange" 0 "0:$EIO_B" "renameatx_np * 1 5"
fault "the exchange, and removing the unused clone" 1 "0:$EIO_B
warning: R/tree/b: could not remove the unused clone R/work/.apfsdedupe-NAME: [Errno 1] Operation not permitted: '.apfsdedupe-NAME'" \
    "renameatx_np * 1 5" "unlinkat .apfsdedupe-* 3 1"

# A clone that was never made is not removed: a removal tried would fail
# here, and be reported. The probe's two removals come first in the count.
fresh
cp "$WORK/fault-hook" "$STATE/hook"
printf '%s\n' "fclonefileat * 1 5" "unlinkat .apfsdedupe-* 3 1" >"$STATE/fail-at"
printf '%s\n' fclonefileat unlinkat >"$STATE/hook-on"
injected files
assert_eq "fault: the clone: with no clone made, no removal is tried" \
    "$RC:$(cat "$ERR"):$(cat "$STATE/seen.2" 2>/dev/null || echo 0)" "0:$EIO_B:2"

# After the exchange the path holds the clone, which carries the duplicate's
# metadata, and the original waits in the work directory.
kept() {
    printf '0:warning: R/tree/b: could not settle it: %s. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.\nskip R/tree/b: could not settle it: %s' "$1" "$1"
}
fault "settling: the original's id" 1 "$(kept "[Errno 5] Input/output error: '.apfsdedupe-NAME'")" \
    "fstatat .apfsdedupe-* 1 5"
fault "settling: the path's id" 1 "$(kept "[Errno 5] Input/output error: 'b'")" "fstatat b 1 5"
fault "settling: opening the original" 1 "$(kept "[Errno 5] Input/output error: '.apfsdedupe-NAME'")" \
    "openat .apfsdedupe-* 4 5"
fault "settling: opening the path" 1 "$(kept "[Errno 5] Input/output error: 'b'")" "openat b 3 5"
fault "settling: the byte compare" 1 "$(kept "[Errno 5] Input/output error")" "read */tree/b 3 5"
fault "settling: removing the original" 1 \
    "$(kept "[Errno 5] Input/output error: '.apfsdedupe-NAME'")" "unlinkat .apfsdedupe-* 3 5"

# Bytes that differ from the canonical's, which only the compare right before
# the exchange reads, skip the duplicate before anything is swapped.
fresh
printf 'X' | dd of="$T/b" bs=1 seek=4999 conv=notrunc 2>/dev/null
injected files
assert_eq "compare: a duplicate whose bytes differ is skipped before the exchange" \
    "$RC:$(cat "$ERR"):$(grep '^skipped' "$OUT"):$(work_files)" \
    "0:skip R/tree/b: changed since scan, no longer identical to R/tree/a:skipped: 1 files:"

# ---- writers ----

# Every writer here gets its standard input from a fifo the test holds open
# on descriptor 7, and leaves, writing if its mode does, when that closes.
# A writer the test starts is its child, which wait waits for. One a hook
# starts is the hook's, so its exit status comes down the fifo w.done, and
# end_writers reads it into WRITER, "none" if no hook started one: a case
# reads what that writer wrote only after it has exited.
open_writers() {
    mkfifo "$R/w.in"
    exec 7<>"$R/w.in"
}
end_writers() {
    exec 7>&-
    wait
    WRITER=none
    if [ -p "$R/w.done" ]; then read -r WRITER <"$R/w.done"; fi
}

# start MODE FILE, in a hook: a writer, in place when the hook returns. One
# hook starts one writer.
cat >"$WORK/start" <<'EOF'
out="$R/w.out.${2##*/}"
mkfifo "$out" "$R/w.done"
{
    "$BUILT/writer" "$1" "$2" <"$R/w.in" >"$out"
    echo "$?" >"$R/w.done"
} 7>&- &
read -r _ <"$out"
EOF
export BUILT

# A duplicate already open for writing is left to its writer, whose later
# write lands at the path.
fresh
open_writers
mkfifo "$R/w.out"
"$BUILT/writer" append "$T/b" <"$R/w.in" >"$R/w.out" 7>&- &
read -r _ <"$R/w.out"
ino=$(stat -f %i "$T/b")
injected ""
end_writers
assert_eq "writer: one holding the duplicate open for writing keeps it, and its write lands" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(tail -c 3 "$T/b"):$(work_files)" \
    "0:skip R/tree/b: open for writing by another process:$ino:NEW:"

# A process holding the duplicate open only for reading writes nothing, and
# does not stop the swap.
# The process table is the one root sees, every process readable but this
# script's shell, which holds nothing of the tree and which neither of the
# run's two scans, the look and the batch's, can read. The reader stays in
# sight of both, so its descriptor is judged and found read-only. Without
# root that is accepted, and the note counts the shell once.
fresh
open_writers
mkfifo "$R/w.out"
"$BUILT/writer" read "$T/b" <"$R/w.in" >"$R/w.out" 7>&- &
read -r _ <"$R/w.out"
ino=$(stat -f %i "$T/b")
: >"$STATE/as-root"
echo "$$" >"$STATE/blind-pid"
injected procs
end_writers
assert_eq "writer: one holding the duplicate open only for reading does not stop the swap" \
    "$RC:$(cat "$ERR"):$(swapped_from "$T/b" "$ino"):$(work_files)" \
    "0::swapped:"
assert_eq "unread: the note counts each process it could not read once" \
    "$(sed -n 's/^note: not running as root, so \([0-9]*\) processes.*/\1/p' "$OUT.raw")" 1

# A writer with the file mapped writable and its descriptor closed can still
# write; only the look, which walks memory maps, sees it.
fresh
open_writers
mkfifo "$R/w.out"
"$BUILT/writer" scribble "$T/b" <"$R/w.in" >"$R/w.out" 7>&- &
read -r _ <"$R/w.out"
ino=$(stat -f %i "$T/b")
injected ""
end_writers
assert_eq "writer: one mapping the duplicate writable, its descriptor closed, keeps it" \
    "$RC:$(cat "$ERR"):$(stat -f %i "$T/b"):$(head -c 3 "$T/b"):$(work_files)" \
    "0:skip R/tree/b: open for writing by another process:$ino:NEW:"

# b saved again after its inspection (lstat call 2), before the look, and
# the new file mapped writable with its descriptor closed: the fresh look
# finds it is no longer the file inspected, so it is left as it is before
# the look would have to find the writer by the new inode.
fresh
open_writers
cat >"$STATE/hook" <<EOF
R='$R'
if [ "\$1 \$2 \$3" = "after lstat 2" ]; then
    rm "$T/b"
    cat "$WORK/content" >"$T/b"
    . "$WORK/start" scribble "$T/b"
    stat -f %i "$T/b" >"$R/saved"
fi
exit 0
EOF
echo lstat >"$STATE/hook-on"
injected files
end_writers
assert_eq "writer: one mapping a file saved over the duplicate after its inspection keeps it, and its write lands" \
    "$RC:$WRITER:$(cat "$ERR"):$(stat -f %i "$T/b"):$(head -c 3 "$T/b"):$(work_files)" \
    "0:0:skip R/tree/b: replaced since it was inspected; left as it is:$(cat "$R/saved"):NEW:"

# One that opens the duplicate after the look, just before the exchange,
# holds the original: the swap is put back, and its write lands at the path.
fresh
open_writers
ino=$(stat -f %i "$T/b")
cat >"$STATE/hook" <<EOF
R='$R'
[ "\$1 \$2 \$3" = "before renameatx_np 1" ] && . "$WORK/start" append "$T/b"
exit 0
EOF
echo renameatx_np >"$STATE/hook-on"
injected files
end_writers
assert_eq "writer: one arriving just before the exchange gets the original back, and its write" \
    "$RC:$WRITER:$(cat "$ERR"):$(stat -f %i "$T/b"):$(tail -c 3 "$T/b"):$(work_files)" \
    "0:0:skip R/tree/b: changed or held open during the swap; restored:$ino:NEW:"

# One that opens the path just after the exchange holds the clone, which the
# swap leaves there: the swap stands, and the write lands at the path.
fresh
open_writers
ino=$(stat -f %i "$T/b")
cat >"$STATE/hook" <<EOF
R='$R'
[ "\$1 \$2 \$3" = "after renameatx_np 1" ] && . "$WORK/start" append "$T/b"
exit 0
EOF
echo renameatx_np >"$STATE/hook-on"
injected files
end_writers
assert_eq "writer: one arriving just after the exchange keeps the clone, and its write lands" \
    "$RC:$WRITER:$(cat "$ERR"):$(swapped_from "$T/b" "$ino"):$(tail -c 3 "$T/b"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //')" \
    "0:0::swapped:NEW::1 files"

# The original written before the exchange and the clone opened after it:
# the original is put back, and the clone, which its writer may still write
# to, is kept and named.
fresh
open_writers
cat >"$STATE/hook" <<EOF
R='$R'
case "\$1 \$2 \$3" in
"before renameatx_np 1") printf X >>"$T/b" ;;
"after renameatx_np 1") . "$WORK/start" append "$T/b" ;;
esac
exit 0
EOF
echo renameatx_np >"$STATE/hook-on"
injected files
end_writers
kept_file="$W/$(work_files)"
assert_eq "writer: on the clone after a changed original, the original is put back and the clone kept" \
    "$RC:$WRITER:$(cat "$ERR"):$(tail -c 1 "$T/b"):$(tail -c 3 "$kept_file"):$(head -c 5000 "$kept_file" | cmp -s - "$T/a" && echo clone)" \
    "0:0:warning: R/tree/b: the original was put back, and a process had the clone open for writing. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the original was put back, and a process had the clone open for writing:X:NEW:clone"
kept_named "writer: on the clone after a changed original"

# ---- the path or the original changing around the exchange ----

# content FILE: what FILE holds: "a" for the canonical's bytes, NEW, or
# "other".
content() {
    if cmp -s "$1" "$T/a"; then
        echo a
    elif cmp -s "$1" "$WORK/new"; then
        echo NEW
    else
        echo other
    fi
}

# changed LABEL HOOK_CASE...: a run whose hook does each "WHEN FUNCTION N)
# ACTION" given, in which $T, $W and $R are this run's and $NEW holds NEW;
# LABEL names the case where it is called.
changed() {
    shift
    fresh
    {
        printf "T='%s' W='%s' R='%s' NEW='%s'\n" "$T" "$W" "$R" "$WORK/new"
        printf 'case "$1 $2 $3" in\n'
        for c in "$@"; do printf '%s ;;\n' "$c"; done
        printf 'esac\nexit 0\n'
    } >"$STATE/hook"
    printf '%s\n' lstat open openat fclonefileat fcopyfile renameatx_np fstatat >"$STATE/hook-on"
    injected files
}

changed "the directory at the exchange" '"before renameatx_np 1") ls -A "$T" | tr "\n" " " >"$R/listing"'
assert_eq "change: at the exchange, the duplicate's directory holds nothing of the run's" \
    "$RC:$(cat "$R/listing")" "0:a b "

# The calls these cases count: lstat 1 and 2 inspect a and b, 3 is b's
# fresh look and 4 a's, before its open in the swap; open 5 is the
# canonical's in the swap, which its check and its clone are made on, after
# open 1 of the work directory's parent, 2 and 3 of a and b for their
# inspection, and 4 of b's directory; openat 1 is the work directory's,
# opened in its parent, 2 and 3 are the probe's, 4 the look at b in the swap
# and 5 the open of b the swap copies from.

# Its extent map was never compared with the canonical's, so it is not
# known not to be a clone of it already, as a swap earlier in the run can
# have made it.
changed "replaced after inspection" \
    '"before lstat 3") rm "$T/b"; cat "$T/a" >"$T/b"; stat -f %i "$T/b" >"$R/saved"'
assert_eq "change: a file saved over the duplicate after its inspection is left as it is" \
    "$RC:$(cat "$ERR"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //'):$([ -s "$R/saved" ] && swapped_from "$T/b" "$(cat "$R/saved")")" \
    "0:skip R/tree/b: replaced since it was inspected; left as it is::0 files:same"

# The same duplicate named twice in a group: both names are inspected before
# the first is swapped, so the second finds the clone that swap made, whose
# extent map was never compared; replacing it again would count its space
# twice.
fresh b b
ino=$(stat -f %i "$T/b")
injected ""
assert_eq "change: a duplicate named twice in a group is replaced once" \
    "$RC:$(cat "$ERR"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //'):$(swapped_from "$T/b" "$ino"):$(content "$T/b")" \
    "0:skip R/tree/b: replaced since it was inspected; left as it is::1 files:swapped:a"

changed "linked after inspection" '"before lstat 3") ln "$T/b" "$R/elsewhere"'
assert_eq "change: a link made after inspection is found by the fresh look" \
    "$RC:$(cat "$ERR"):$(work_files)" \
    "0:skip R/tree/b: hard-linked (2 links); cloning would break the link and reclaim nothing:"

changed "locked after inspection" '"before lstat 3") chflags uchg "$T/b"'
assert_eq "change: a duplicate made immutable after inspection is found before the clone" \
    "$RC:$(cat "$ERR"):$(work_files)" \
    "0:skip R/tree/b: immutable or undeletable; skipped without cloning:"

# Linked after inspection and held open for writing: the candidate check on
# the fresh look comes before the writer check, so the link is the reason.
fresh
open_writers
mkfifo "$R/w.out"
"$BUILT/writer" hold "$T/b" <"$R/w.in" >"$R/w.out" 7>&- &
read -r _ <"$R/w.out"
printf '[ "$1 $2 $3" = "before lstat 3" ] && ln "%s" "%s"\nexit 0\n' "$T/b" "$R/elsewhere" >"$STATE/hook"
echo lstat >"$STATE/hook-on"
injected files
end_writers
assert_eq "change: linked after inspection and held, the link is the reason given" \
    "$RC:$(cat "$ERR")" \
    "0:skip R/tree/b: hard-linked (2 links); cloning would break the link and reclaim nothing"

changed "the canonical locked" '"before open 5") chflags uchg "$T/a"'
assert_eq "change: a canonical made immutable after inspection stops the swap before the clone" \
    "$RC:$(cat "$ERR"):$(work_files)" \
    "0:skip R/tree/b: its canonical R/tree/a is now immutable or undeletable; skipped without cloning:"

# A canonical its cloud provider evicted after its inspection: the clone
# would download it, so the duplicate is skipped before the canonical is
# opened.
changed "the canonical evicted" '"before lstat 4") echo "$T/a" >"$R/state/dataless"'
assert_eq "change: a canonical made dataless after inspection stops the swap before its open" \
    "$RC:$(cat "$ERR"):$(work_files)" \
    "0:skip R/tree/b: its canonical R/tree/a is now dataless (cloud-evicted); skipped to avoid forcing a download:"

# Evicted after that lstat and before the descriptor the clone would be made
# from is read: its flags stop the swap before the clone is attempted.
changed "the canonical evicted after its open" \
    '"after open 5") echo "$T/a" >"$R/state/dataless"' \
    '"before fclonefileat 1") : >"$R/cloned"'
assert_eq "change: a canonical made dataless after its open stops the swap before the clone" \
    "$RC:$(cat "$ERR"):$(work_files):$([ -e "$R/cloned" ] && echo cloned)" \
    "0:skip R/tree/b: its canonical R/tree/a is now dataless (cloud-evicted); skipped to avoid forcing a download::"

# A canonical that has become a directory since inspection: cloned, it would
# put a directory in the work directory that the cleanup cannot remove, so
# the duplicate is skipped before the clone.
changed "the canonical a directory" '"before open 5") rm "$T/a"; mkdir "$T/a"'
assert_eq "change: a canonical that is no longer a regular file stops the swap before the clone" \
    "$RC:$(cat "$ERR"):$(cmp -s "$WORK/content" "$T/b" && echo same):$(work_files)" \
    "0:skip R/tree/b: its canonical R/tree/a is no longer a regular file; skipped without cloning:same:"

# The canonical's name replaced by a directory after its check, just before
# the clone: the clone is made from the descriptor the check was made on, so
# it is of the file that was checked, and no directory reaches the work
# directory.
changed "the canonical replaced after its check" \
    '"before fclonefileat 1") mv "$T/a" "$R/checked"; mkdir "$T/a"'
assert_eq "change: a canonical replaced after its check, the clone is of the file checked" \
    "$RC:$(cat "$ERR"):$("$BUILT/fileops" shares "$R/checked" "$T/b"):$(work_files)" \
    "0::ok shares:"

# A duplicate that has become a fifo since its fresh look: the swap's opens
# do not wait for a writer, and the device-and-inode check turns the fifo
# away. Should an open wait, the engine's bound ends it, so a regression
# fails the case rather than hanging the suite.
fresh
echo "$BOUND" >"$STATE/alarm"
printf '[ "$1 $2 $3" = "before openat 4" ] || exit 0\nrm "%s"; mkfifo "%s"\n' "$T/b" "$T/b" \
    >"$STATE/hook"
echo openat >"$STATE/hook-on"
injected files
assert_eq "change: a duplicate that became a fifo is left as it is, and no open waits for a writer" \
    "$RC:$(cat "$ERR"):$([ -p "$T/b" ] && echo fifo):$(work_files)" \
    "0:skip R/tree/b: replaced since it was checked; left as it is:fifo:"

# The same for the inspection's open: the duplicate becomes a fifo between
# the inspection's lstat and its open, with the same bound. The open does
# not wait, the fifo gives no extent map, and the fresh lstat before the
# swap passes it over as not a regular file, with no skip counted, as the
# inspection passes over one.
fresh
echo "$BOUND" >"$STATE/alarm"
printf '[ "$1 $2 $4" = "before open %s" ] || exit 0\nrm "%s"; mkfifo "%s"\n' "$T/b" "$T/b" "$T/b" \
    >"$STATE/hook"
echo open >"$STATE/hook-on"
injected files
assert_eq "change: a duplicate that became a fifo before the inspection's open is passed over, and the open does not wait" \
    "$RC:$(cat "$ERR"):$([ -p "$T/b" ] && echo fifo):$(work_files):$(cat "$OUT")" \
    "0::fifo::reclaimed: 0.0 B allocated (0.0 B logical) across 0 files"

changed "replaced after the look" '"before openat 5") rm "$T/b"; cat "$T/a" >"$T/b"'
assert_eq "change: a file saved over the duplicate after the swap's look is left as it is" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(work_files)" \
    "0:skip R/tree/b: replaced since it was checked; left as it is:a:"

changed "locked after the look" '"before fclonefileat 1") chflags uchg "$T/b"'
assert_eq "change: a duplicate made immutable after the swap's look is left as it is" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(work_files)" \
    "0:skip R/tree/b: immutable or undeletable; left as it is:a:"

# A deny-delete entry added once the clone is made is found on the
# duplicate's descriptor before its metadata, the entry with it, is copied
# to the clone, so the clone can still be removed.
changed "denied deletion after the clone" '"after fclonefileat 1") chmod +a "everyone deny delete" "$T/b"'
# shellcheck disable=SC2010  # ls -le is how the shell reads a file's ACL
assert_eq "change: a deny-delete entry added after the clone stops the swap, and the clone is removed" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(work_files):$(ls -le "$T/b" | grep -c 'deny delete')" \
    "0:skip R/tree/b: an ACL entry denies deleting it; left as it is:a::1"
chmod -N "$T/b"

# A write in place after the compare and before the metadata copy, then a
# file saved over the path after the exchange: the original's id was taken
# before the compare, so the write shows as a change and the original, which
# holds it, is kept and named rather than removed.
changed "written after the compare, then saved over" \
    '"before fcopyfile 1") printf X | dd of="$T/b" conv=notrunc 2>/dev/null' \
    '"after renameatx_np 1") rm "$T/b"; cat "$NEW" >"$T/b"'
assert_eq "change: written after the compare and then saved over, the original is kept with its write" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(head -c 1 "$W"/.apfsdedupe-* 2>/dev/null)" \
    "0:warning: R/tree/b: the path changed during the swap, and the original changed. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the path changed during the swap, and the original changed:NEW:X"
kept_named "change: written after the compare and then saved over"

changed "replaced before the exchange" '"before renameatx_np 1") rm "$T/b"; cat "$NEW" >"$T/b"'
assert_eq "change: a file saved over the duplicate just before the exchange is put back" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(work_files)" \
    "0:skip R/tree/b: changed or held open during the swap; restored:NEW:"

changed "written in place before the exchange" \
    '"before renameatx_np 1") printf NEW | dd of="$T/b" conv=notrunc 2>/dev/null'
assert_eq "change: a write in place just before the exchange is put back at the path" \
    "$RC:$(cat "$ERR"):$(head -c 3 "$T/b"):$(work_files)" \
    "0:skip R/tree/b: changed or held open during the swap; restored:NEW:"

changed "replaced after the exchange" '"after renameatx_np 1") rm "$T/b"; cat "$NEW" >"$T/b"'
assert_eq "change: a file saved over the clone stays, and the swap is not counted" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //')" \
    "0:skip R/tree/b: written after the swap; left as written:NEW::0 files"

changed "both changed after the exchange" \
    '"after renameatx_np 1") rm "$T/b"; cat "$NEW" >"$T/b"; f=$(echo "$W"/.apfsdedupe-*); printf X >>"$f"'
assert_eq "change: with both sides changed, the save stays and the original is kept" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(tail -c 1 "$W"/.apfsdedupe-*)" \
    "0:warning: R/tree/b: the path changed during the swap, and the original changed. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the path changed during the swap, and the original changed:NEW:X"
kept_named "change: with both sides changed"

# A save over the path between settlement's first look at it (fstatat call
# 2, after the original's) and its compare: the compare reads the save, and
# the original is kept rather than removed.
changed "saved during settlement" '"after fstatat 2") rm "$T/b"; cat "$NEW" >"$T/b"'
assert_eq "change: a save during settlement stays at the path, and the original is kept" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(content "$W"/.apfsdedupe-*)" \
    "0:warning: R/tree/b: the path changed during settlement, and the original was kept. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the path changed during settlement, and the original was kept:NEW:a"
kept_named "change: a save during settlement"

# The original's bytes changed in place after the exchange with its inode,
# size and modification time as they were, so only the compare can see it;
# the test checks that the id was kept. The compare cannot say which side
# was written, so the original is put back and the clone kept and named.
changed "the original's bytes, its id unchanged" \
    '"after renameatx_np 1") f=$(echo "$W"/.apfsdedupe-*); stat -f "%i %Fm %z" "$f" >"$R/id.before"; touch -r "$f" "$R/when"; printf NEW | dd of="$f" conv=notrunc 2>/dev/null; touch -m -r "$R/when" "$f"; stat -f "%i %Fm %z" "$f" >"$R/id.after"'
assert_eq "change: bytes changed with the id kept are found by the compare and put back, the clone kept" \
    "$RC:$(cat "$ERR"):$(head -c 3 "$T/b"):$(content "$W"/.apfsdedupe-*):$(cmp -s "$R/id.before" "$R/id.after" && echo same-id)" \
    "0:warning: R/tree/b: the original was put back, and its bytes and the clone's differed. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the original was put back, and its bytes and the clone's differed:NEW:a:same-id"
kept_named "change: bytes changed with the id kept"

# The same on the clone's side: a write to the path, which holds the clone,
# with its modification time put back. The original goes back to the path,
# and the written clone stays in the work directory, since a write through a
# mapping made after the swap reaches the modification time late too.
changed "the clone's bytes, its id unchanged" \
    '"after renameatx_np 1") stat -f "%i %Fm %z" "$T/b" >"$R/id.before"; touch -r "$T/b" "$R/when"; printf NEW | dd of="$T/b" conv=notrunc 2>/dev/null; touch -m -r "$R/when" "$T/b"; stat -f "%i %Fm %z" "$T/b" >"$R/id.after"'
assert_eq "change: the clone's bytes changed with its id kept: the original is put back, the written clone kept" \
    "$RC:$(cat "$ERR"):$(content "$T/b"):$(head -c 3 "$W"/.apfsdedupe-* 2>/dev/null):$(cmp -s "$R/id.before" "$R/id.after" && echo same-id)" \
    "0:warning: R/tree/b: the original was put back, and its bytes and the clone's differed. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the original was put back, and its bytes and the clone's differed:a:NEW:same-id"
kept_named "change: the clone's bytes changed with its id kept"

# ---- faults in putting a swap back ----

# rollback LABEL WORK FAULT: the original written in place before the
# exchange, so settlement puts it back, with FAULT made.
rollback() {
    fresh
    cp "$WORK/fault-hook" "$STATE/fault"
    cat >"$STATE/hook" <<EOF
[ "\$1 \$2 \$3" = "before renameatx_np 1" ] && printf X >>"$T/b"
. "\$INJECT_STATE/fault" "\$@"
EOF
    echo "$3" >"$STATE/fail-at"
    printf '%s\n' renameatx_np "${3%% *}" | sort -u >"$STATE/hook-on"
    injected files
    assert_eq "put back: $1: kept, and reported" \
        "$RC:$(work_files | wc -w | tr -d ' '):$(grep -c '^warning: R/tree/b: could not settle it: \[Errno 5\]' "$ERR")" \
        "0:$2:1"
}
rollback "sampling the path again" 1 "fstatat b 2 5"
assert_eq "put back: sampling the path again: the path still holds the clone, the work directory the written original" \
    "$(cmp -s "$T/a" "$T/b" && echo clone):$(tail -c 1 "$W"/.apfsdedupe-*)" clone:X
kept_named "put back: sampling the path again"
rollback "the exchange back" 1 "renameatx_np * 2 5"
assert_eq "put back: the exchange back: the path still holds the clone, the work directory the written original" \
    "$(cmp -s "$T/a" "$T/b" && echo clone):$(tail -c 1 "$W"/.apfsdedupe-*)" clone:X
kept_named "put back: the exchange back"
rollback "the clone's id" 1 "fstatat .apfsdedupe-* 2 5"
assert_eq "put back: the clone's id: the original is back, and the clone kept" \
    "$(tail -c 1 "$T/b"):$(cmp -s "$T/a" "$W"/.apfsdedupe-* && echo clone)" "X:clone"
rollback "removing the clone" 1 "unlinkat .apfsdedupe-* 3 5"
assert_eq "put back: removing the clone: the original is back, and the clone kept" \
    "$(tail -c 1 "$T/b"):$(cmp -s "$T/a" "$W"/.apfsdedupe-* && echo clone)" "X:clone"

# nth WHEN FILE K ACTION: a hook line doing ACTION just WHEN (before or
# after) the Kth lstat of FILE. A file's first lstat is its inspection, and
# a duplicate's second its fresh look before its swap.
nth() {
    counter="$R/n.$1.${2##*/}"
    printf 'if [ "$1 $2 $4" = "%s lstat %s" ]; then n=$(($(cat "%s" 2>/dev/null || echo 0) + 1)); echo "$n" >"%s"; if [ "$n" = %s ]; then %s; fi; fi\n' \
        "$1" "$2" "$counter" "$counter" "$3" "$4"
}

# ---- scans that cannot be relied on ----

# AS_ROOT, in a hook: from here on, the process table as root sees it,
# every process readable. Set once the work directory has passed its checks,
# which would refuse one owned by another user than root.
AS_ROOT='[ "$1 $2 $3" = "after flock 1" ] && echo 0 >"$INJECT_STATE/euid" && : >"$INJECT_STATE/as-root"'

# With every process read, as root reads them, there is nothing to note.
fresh
printf '%s\nexit 0\n' "$AS_ROOT" >"$STATE/hook"
echo flock >"$STATE/hook-on"
injected "files procs"
assert_eq "unread: with every process read, the summary has no note" "$RC:$(cat "$ERR"):$(cat "$OUT.raw")" \
    "0::cloned $T/a -> $T/b  (8.0 KiB allocated (4.9 KiB logical))
reclaimed: 8.0 KiB allocated (4.9 KiB logical) across 1 files"

# As root, a batch's scan that could not read one process, a process of the
# test's own: each swap in it is put back, its clone kept since nothing showed
# it unwritten, the duplicates after it are not tried, the report names the
# process, and the run exits 71. The process turns unreadable at c's fresh
# look, after b's swap, and the clock moves there, so d finds the batch due.
# The test holds d open for writing throughout, so the look saw it held;
# once the run has stopped, d is reported as not tried, not as in use. The
# test holds it itself because a second process waiting on the writers' fifo
# can miss its end of file and never leave.
fresh b c d
open_writers
printf 'idle' >"$R/idle"
mkfifo "$R/w.out"
"$BUILT/writer" read "$R/idle" <"$R/w.in" >"$R/w.out" 7>&- &
read -r idle_pid <"$R/w.out"
exec 8>>"$T/d"
{
    echo "$AS_ROOT"
    nth after "$T/c" 2 "echo $idle_pid >'$STATE/blind-pid'; echo 250000000 >'$STATE/clock'"
    echo "exit 0"
} >"$STATE/hook"
printf '%s\n' flock lstat >"$STATE/hook-on"
ino=$(stat -f %i "$T/b")
ino_c=$(stat -f %i "$T/c")
injected "files procs clock"
exec 8>&-
end_writers
assert_eq "unreliable: as root, a process the batch's scan cannot read stops the run with 71" \
    "$RC:$(cat "$ERR")" \
    "71:warning: a scan for open files could not be relied on, so this run replaces no more files. Each file it swapped and cannot verify is put back or kept, with a warning naming what to check, and the summary says what could not be checked.
warning: R/tree/b: the original was put back, and processes could not be checked for writers to the clone. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/b: the original was put back, and processes could not be checked for writers to the clone
warning: R/tree/c: the original was put back, and processes could not be checked for writers to the clone. Check R/work/.apfsdedupe-NAME; it may hold data that is not at that path.
skip R/tree/c: the original was put back, and processes could not be checked for writers to the clone
skip R/tree/d: not swapped: the run stopped replacing files"
assert_eq "unreliable: the report names the process and what was left" \
    "$(sed -n '/^warning: a scan/,$p' "$OUT")" \
    "warning: a scan for open files could not be relied on, so this run stopped replacing files:
  pid $idle_pid (writer): Operation not permitted
  Each swap it could not verify has a warning above naming a file in the work directory to check, and 1 more files were left as they were, so this run may have reclaimed less.
  This should not happen. A failure that keeps happening is worth investigating: please report it with the lines above."
assert_eq "unreliable: the originals are back at their paths, the clones kept, d untouched" \
    "$(stat -f %i "$T/b") $(stat -f %i "$T/c"):$(for f in "$W"/.apfsdedupe-*; do content "$f"; done | tr '\n' ' '):$(meta d | cmp -s - "$R/before.d" && echo same)" \
    "$ino $ino_c:a a :same"

# A look as root that cannot read any process's memory map: nothing is
# swapped, and the report lists the first processes and counts the rest.
fresh b c
# lstat call 3 is the inspection of c, after the probe and before the look.
cat >"$STATE/hook" <<EOF
$AS_ROOT
[ "\$1 \$2 \$3" = "before lstat 3" ] && echo 1 >"$STATE/maps-errno"
exit 0
EOF
printf '%s\n' flock lstat >"$STATE/hook-on"
ino=$(stat -f %i "$T/b")
injected "files procs"
assert_eq "unreliable: as root, a look that cannot read memory maps swaps nothing, and exits 71" \
    "$RC:$(grep -c '^skip .*: not swapped: the run stopped replacing files$' "$ERR"):$(stat -f %i "$T/b"):$(work_files)" \
    "71:2:$ino:"
listed=$(sed -n 's/^  pid \([0-9]*\) .*/\1/p' "$OUT")
assert_eq "unreliable: the processes are listed in pid order" "$listed" "$(echo "$listed" | sort -n)"
assert_eq "unreliable: the report shows the first processes and counts the rest" \
    "$(grep -c '^  pid [0-9]* (.*): cannot read its memory map: Operation not permitted$' "$OUT"):$(grep -c '^  \.\.\.and [1-9][0-9]* more$' "$OUT")" \
    "20:1"

# Without root, a batch's scan that cannot list processes at all.
fresh
cat >"$STATE/hook" <<EOF
[ "\$1 \$2 \$3" = "after renameatx_np 1" ] && echo 12 >"$STATE/list-errno"
exit 0
EOF
echo renameatx_np >"$STATE/hook-on"
ino=$(stat -f %i "$T/b")
injected "files procs"
assert_eq "unreliable: a process list that fails stops the run with 71, and says why" \
    "$RC:$(grep -c '^warning: R/tree/b: the original was put back, and processes could not be checked' "$ERR"):$(sed -n '2p' "$OUT.raw" | sed -n '/^warning: a scan/p' | wc -l | tr -d ' '):$(grep -x '  could not list processes: Cannot allocate memory' "$OUT")" \
    "71:1:0:  could not list processes: Cannot allocate memory"
# Without root the usual note calls blind spots normal; this one is a fault,
# and neither file is cleared by a scan that looked at no process.
assert_eq "unreliable: a process list that fails puts the original back and keeps the clone" \
    "$(stat -f %i "$T/b"):$(work_files | wc -w | tr -d ' '):$(grep -c '^warning: a scan for open files could not be relied on' "$OUT")" \
    "$ino:1:1"

# Once the run has stopped, the look is not made again when it comes due:
# the clock passes 300 s at b's exchange and process lists fail from there,
# so c finds the look due, settles the batch first, whose scan fails, and
# makes no look: only that one scan warns.
fresh b c
cat >"$STATE/hook" <<EOF
[ "\$1 \$2 \$3" = "after renameatx_np 1" ] && echo 12 >"$STATE/list-errno" && echo 300000000000 >"$STATE/clock"
exit 0
EOF
echo renameatx_np >"$STATE/hook-on"
injected "files procs clock"
assert_eq "unreliable: once stopped, the look is not made again when due" \
    "$RC:$(grep -c '^warning: a scan for open files could not be relied on' "$ERR"):$(grep -c '^skip R/tree/c: not swapped: the run stopped replacing files$' "$ERR")" \
    "71:1:1"

# ---- the bounds of a batch ----

# Settled once its oldest swap has waited a quarter of a second, before the
# next duplicate is tried. The clock moves at c's fresh look, after b's swap
# and before c's, and d's fresh look counts the swaps still pending: none,
# and not a nanosecond sooner, both.
for at in 249999999:2 250000000:0; do
    fresh b c d
    {
        nth after "$T/c" 2 "echo ${at%:*} >'$STATE/clock'"
        nth before "$T/d" 2 "ls -A '$W' | wc -l | tr -d ' ' >>'$R/counts'"
        echo "exit 0"
    } >"$STATE/hook"
    printf '%s\n' lstat >"$STATE/hook-on"
    injected "files clock"
    assert_eq "batch: settled when its oldest swap has waited 250 ms (clock ${at%:*} ns)" \
        "$RC:$(cat "$R/counts"):$(work_files)" "0:${at#*:}:"
done

# A swap's wait starts at its exchange, not when the swap began: the clock
# moves during b's clone, and c's swap still joins b's batch, so d's fresh
# look finds both pending.
fresh b c d
{
    printf '[ "$1 $2 $3" = "after fclonefileat 1" ] && echo 250000000 >"%s/clock"\n' "$STATE"
    nth before "$T/d" 2 "ls -A '$W' | wc -l | tr -d ' ' >>'$R/counts'"
    echo "exit 0"
} >"$STATE/hook"
printf '%s\n' fclonefileat lstat >"$STATE/hook-on"
injected "files clock"
assert_eq "batch: a swap's wait starts at its exchange, not at its clone" \
    "$RC:$(cat "$STATE/clock"):$(cat "$R/counts"):$(work_files)" "0:250000000:2:"

# Settled before the next file's inspection, so a batch does not wait out a
# group's inspection: in the second group, the clock moves at x's inspection,
# and y is inspected with the first group's swap settled.
fresh
cat "$WORK/content" >"$T/x"
cat "$WORK/content" >"$T/y"
printf '{"groups":[{"files":["%s","%s"]},{"files":["%s","%s"]}]}' "$T/a" "$T/b" "$T/x" "$T/y" >"$IN"
{
    printf '[ "$1 $2 $4" = "after lstat %s" ] && echo 250000000 >"%s/clock"\n' "$T/x" "$STATE"
    printf '[ "$1 $2 $4" = "before lstat %s" ] && ls -A "%s" | wc -l | tr -d " " >>"%s/counts"\n' "$T/y" "$W" "$R"
    echo "exit 0"
} >"$STATE/hook"
echo lstat >"$STATE/hook-on"
injected "files clock"
assert_eq "batch: due, it is settled before the next file is inspected" \
    "$RC:$(head -n 1 "$R/counts")" "0:0"

# Settled before the next duplicate when the duplicate between is skipped:
# c is gone at its fresh look, where the clock moves, and d's fresh look
# finds the batch settled.
fresh b c d
{
    nth before "$T/c" 2 "rm '$T/c'"
    nth after "$T/c" 2 "echo 250000000 >'$STATE/clock'"
    nth before "$T/d" 2 "ls -A '$W' | wc -l | tr -d ' ' >>'$R/counts'"
    echo "exit 0"
} >"$STATE/hook"
echo lstat >"$STATE/hook-on"
injected "files clock"
assert_eq "batch: due during a skipped duplicate, it is settled before the next is looked at" \
    "$RC:$(cat "$R/counts"):$(grep -c '^skip R/tree/c: ' "$ERR")" "0:0:1"

# Full at SETTLE_MAX_PENDING swaps with the clock still: 259 duplicates are
# settled as 128, 128 and the 3 the end of the report leaves.
fresh
files="\"$T/a\""
i=0
while [ "$i" -lt 259 ]; do
    i=$((i + 1))
    cat "$WORK/content" >"$T/d$i"
    files="$files,\"$T/d$i\""
done
printf '{"groups":[{"files":[%s]}]}' "$files" >"$IN"
{
    printf '[ "$1 $2" = "before fclonefileat" ] && : >"%s/armed"\n' "$R"
    printf '[ "$1 $2" = "before proc_listpids" ] && [ -e "%s/armed" ] && ls -A "%s" | wc -l | tr -d " " >>"%s/counts"\n' "$R" "$W" "$R"
    echo "exit 0"
} >"$STATE/hook"
printf '%s\n' fclonefileat proc_listpids >"$STATE/hook-on"
injected "files procs clock"
assert_eq "batch: full at 128 swaps, each batch is settled against a scan of its own" \
    "$RC:$(tr '\n' ' ' <"$R/counts"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //')" \
    "0:128 128 3 ::259 files"

# The look is made again once 300 seconds have passed since the last: a
# mapping made after the first look is seen by the second, at 300 s exactly.
for at in 299999999999:swapped 300000000000:kept; do
    fresh b c
    open_writers
    ino=$(stat -f %i "$T/c")
    cat >"$STATE/hook" <<EOF
R='$R'
if [ "\$1 \$2 \$3" = "after renameatx_np 1" ]; then
    echo ${at%:*} >"$STATE/clock"
    . "$WORK/start" map "$T/c"
    : >"$R/armed"
fi
if [ "\$1 \$2" = "before proc_listpids" ] && [ -e "$R/armed" ]; then
    ls -A "$W" | wc -l | tr -d ' ' >>"$R/counts"
fi
exit 0
EOF
    printf '%s\n' renameatx_np proc_listpids >"$STATE/hook-on"
    injected "files procs clock"
    end_writers
    held=$(grep -cx 'skip R/tree/c: open for writing by another process' "$ERR" || true)
    case "$(swapped_from "$T/c" "$ino"):$held" in
        swapped:0) outcome=swapped ;;
        same:1) outcome=kept ;;
        *) outcome="neither ($(swapped_from "$T/c" "$ino"), $held skip lines)" ;;
    esac
    assert_eq "look: made again at 300 s, not before (clock ${at%:*} ns)" "$RC:$WRITER:$outcome" \
        "0:0:${at#*:}"
    if [ "${at#*:}" = kept ]; then
        # The batch's scan, with b pending, then the look, with nothing.
        assert_eq "look: the batch is settled before the look is made" "$(tr '\n' ' ' <"$R/counts")" "1 0 "
    fi
done

# The look judges a duplicate by the inode the path held when it was
# sampled. Here c is saved again, same bytes, new inode, while b's batch is
# settled before the look, and the new file mapped writable with its
# descriptor closed, which only the look can see: c is left as it is, with
# its writer's write, and b's swap stands.
fresh b c
open_writers
ino=$(stat -f %i "$T/b")
cat >"$STATE/hook" <<EOF
R='$R'
if [ "\$1 \$2 \$3" = "after renameatx_np 1" ]; then
    echo 300000000000 >"$STATE/clock"
    : >"$R/armed"
fi
if [ "\$1 \$2" = "before proc_listpids" ] && [ -e "$R/armed" ] && [ ! -e "$R/saved" ]; then
    rm "$T/c"
    cat "$WORK/content" >"$T/c"
    . "$WORK/start" scribble "$T/c"
    stat -f %i "$T/c" >"$R/saved"
fi
exit 0
EOF
printf '%s\n' renameatx_np proc_listpids >"$STATE/hook-on"
injected "files procs clock"
end_writers
assert_eq "look: a duplicate saved again and mapped before the look is left as it is, and the batch's swap stands" \
    "$RC:$WRITER:$(cat "$ERR"):$(stat -f %i "$T/c"):$(head -c 3 "$T/c"):$(swapped_from "$T/b" "$ino"):$(work_files):$(sed -n '/^reclaimed/,$p' "$OUT")" \
    "0:0:skip R/tree/c: replaced since it was checked; left as it is
progress: 3 of 3 files checked (100%), 1 cloned, 1 skipped, 5m00s elapsed:$(cat "$R/saved"):NEW:swapped::reclaimed: 8.0 KiB allocated (4.9 KiB logical) across 1 files
skipped: 1 files
  1  changed between the scan and the clone"

# A look that fails after a batch settled cleanly: the swap it settled
# stands, and nothing after it is swapped. The clock passes the look's
# interval at b's exchange; the first process list after is the batch's
# scan, at c's refusal check, and the second the look's, which fails.
fresh b c
cat >"$STATE/hook" <<EOF
if [ "\$1 \$2 \$3" = "after renameatx_np 1" ]; then
    echo 300000000000 >"$STATE/clock"
    : >"$R/armed"
fi
if [ "\$1 \$2" = "before proc_listpids" ] && [ -e "$R/armed" ]; then
    echo x >>"$R/lists"
    [ "\$(wc -l <"$R/lists")" -eq 2 ] && echo 12 >"$STATE/list-errno"
fi
exit 0
EOF
printf '%s\n' renameatx_np proc_listpids >"$STATE/hook-on"
injected "files procs clock"
assert_eq "unreliable: a look that fails after a clean batch keeps that batch's swap, and swaps no more" \
    "$RC:$(cat "$ERR"):$(work_files):$(grep '^reclaimed' "$OUT" | sed 's/.* across //')" \
    "71:warning: a scan for open files could not be relied on, so this run replaces no more files. Each file it swapped and cannot verify is put back or kept, with a warning naming what to check, and the summary says what could not be checked.
skip R/tree/c: not swapped: the run stopped replacing files
progress: 3 of 3 files checked (100%), 1 cloned, 1 skipped, 5m00s elapsed::1 files"

# ---- standard error that cannot be written ----

# The warnings that name the files a swap kept go to standard error. One
# that cannot be written, here a descriptor open only for reading, fails the
# run, which says on standard output where to look.
fresh
RC=0
"$ENGINE" apply --apply --work-dir "$W" <"$IN" >"$OUT.raw" 2<"$WORK/new" || RC=$?
assert_eq "stderr: an apply that cannot write to standard error fails, and says where to look" \
    "$RC:$(tail -n 1 "$OUT.raw" | sed "s|$R|R|g")" \
    "1:error: could not write warnings to standard error; check R/work for files a swap kept"

# ---- the swap's anchor ----

# The duplicate's directory renamed, and a symlink to another put at its
# name, just after the swap opened it: every step goes through the open
# directory, so the clone lands in the renamed one and the other is not
# touched.
fresh
mkdir "$R/src" "$R/elsewhere"
mv "$T/a" "$R/src/a"
cat "$WORK/content" >"$R/elsewhere/b"
printf '{"groups":[{"files":["%s","%s"]}]}' "$R/src/a" "$T/b" >"$IN"
cat >"$STATE/hook" <<EOF
[ "\$1 \$2 \$4" = "after open $T" ] && mv "$T" "$R/moved" && ln -s "$R/elsewhere" "$T"
exit 0
EOF
echo open >"$STATE/hook-on"
ino=$(stat -f %i "$R/elsewhere/b")
injected files
assert_eq "anchor: a swap stays in the directory it opened when its name is replaced by a symlink" \
    "$RC:$(cat "$ERR"):$("$BUILT/fileops" shares "$R/src/a" "$R/moved/b"):$(stat -f %i "$R/elsewhere/b"):$(names "$R/moved")" \
    "0::ok shares:$ino:b"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
