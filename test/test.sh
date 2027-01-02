#!/bin/sh
# Integration test for apfs-dedupe: the engine's apply, the wrapper
# apfs-dedupe.sh and the installer install-daily.sh, and then each
# test/test_*.sh script, whose header says what it covers.
#
# These are not change-detectors: each case guards a correctness or safety
# invariant that is the whole reason this tool exists rather than `fclones
# dedupe` -- metadata/ACL fidelity, the dry-run contract, fail-safe on locked
# files, and the false-equal guard. They drive the engine's apply with
# hand-built fclones-shaped JSON so the apply is exercised directly. The wrapper cases
# use real fclones to pin the external JSON/argv contract.
#
# Runs as the invoking user (no sudo); scratch lives on the APFS data volume
# so clonefile actually shares extents.
set -eu
# Cases here and in each test/test_*.sh compare the modes of files they make,
# which the caller's umask would otherwise decide.
umask 022

HERE=$(
    unset CDPATH
    cd -- "$(dirname -- "$0")" && pwd
)
WORK=$(mktemp -d /private/tmp/apfsdedupe-test.XXXXXX)
# A home of the suite's own: fclones keeps its hash cache, which the wrapper
# locks, under HOME, and a test run must neither use nor contend for the invoking user's.
HOME="$WORK/home"
mkdir -p "$HOME"
export HOME
FAT_MOUNT=""
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    if [ -n "$FAT_MOUNT" ]; then
        /usr/bin/hdiutil detach -quiet "$FAT_MOUNT" || return 1
    fi
    chflags -R nouchg "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
# After a set -u abort, macOS /bin/sh enters an EXIT trap with a stale $?, so
# a run that stopped short would exit 0; RUN_COMPLETE tells the trap it did not.
RUN_COMPLETE=0
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; cleanup; exit "$_trap_rc"' EXIT INT TERM

# The suite builds what it runs, so it never tests an engine older than its
# source, and runs it from a copy of the tree. The engine there is the
# sanitizer build, or with "release" the -O2 build make leaves in lib/, which
# is what users run and where a miscompile that rests on undefined behaviour
# would show, or with "tsan" the thread-sanitizer build, which runs only the
# two scripts that hold the cases written for the pool (below). Every build
# has each warning as an error, the -O2 one too, as CI's does.
case "${1:-}" in
    "") BUILT="$HERE/../build/sanitize/apfs-dedupe-engine" ;;
    release) BUILT="$HERE/../lib/apfs-dedupe-engine" ;;
    tsan) BUILT="$HERE/../build/tsan/apfs-dedupe-engine" ;;
    *)
        echo "usage: sh test/test.sh [release | tsan]" >&2
        exit 2
        ;;
esac
make -s -C "$HERE/.." WERROR=-Werror all test-build
if [ "${1:-}" = tsan ]; then
    make -s -C "$HERE/.." test-tsan
fi
TREE="$WORK/tree"
mkdir -p "$TREE/lib"
cp "$HERE/../apfs-dedupe.sh" "$HERE/../install-daily.sh" "$TREE/"
cp "$HERE/../lib/"*.sh "$TREE/lib/"
cp "$BUILT" "$TREE/lib/"
ENGINE="$TREE/lib/apfs-dedupe-engine"
SCRIPT="$TREE/apfs-dedupe.sh"
INJECT="$HERE/../build/test"

FAILED=0

# The thread sanitizer reports a race between the pool's threads and the main
# thread, which the other two builds cannot see. A report ends the engine, so
# the case that ran it fails. Every case that does not load the files library
# runs the engine on its threads, in each build; this mode runs the two
# scripts that hold the cases written for the pool, for the inspection and
# the listing, since the rest were written for something else and would add
# this slower build's run time.
if [ "${1:-}" = tsan ]; then
    TSAN_OPTIONS=halt_on_error=1:abort_on_error=1
    export TSAN_OPTIONS
    if ! sh "$HERE/test_prefilter.sh" "$ENGINE" "$INJECT"; then FAILED=1; fi
    if ! sh "$HERE/test_apply_trees.sh" "$ENGINE" "$INJECT"; then FAILED=1; fi
    echo
    if [ "$FAILED" -eq 0 ]; then echo "all tests passed"; else echo "some tests FAILED"; fi
    [ "$FAILED" -eq 0 ] || exit "$FAILED"
    RUN_COMPLETE=1
    exit 0
fi
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
    printf 'FAIL: %s\n' "$1"
    FAILED=1
}
assert_eq() { # assert_eq LABEL ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

report() { # report CANONICAL DUP  ->  fclones-shaped JSON on stdout
    size=$(stat -f '%z' "$1")
    printf '{"header":{"stats":{"redundant_file_count":1,"redundant_file_size":%s}},' "$size"
    printf '"groups":[{"file_len":%s,"file_hash":"test","files":["%s","%s"]}]}' "$size" "$1" "$2"
}
ino() { stat -f '%i' "$1"; }
perms() { stat -f '%Lp' "$1"; }
mtime() { stat -f '%m' "$1"; }
born() { stat -f '%B' "$1"; }

# ---- --apply clones and preserves all metadata, including the ACL ----
d="$WORK/meta"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
chmod 644 "$d/canon"
chmod 600 "$d/dup"
xattr -w com.example.tag DUPVAL "$d/dup"
chmod +a "everyone allow read" "$d/dup"
# A creation time that is neither the canonical's nor the duplicate's own
# modification time. A clone starts with its source's, and setting an older
# modification time on it drags the creation time back to that, so either of
# those showing up after the apply is the clone's, not the duplicate's.
touch -t 201901010101 "$d/dup"
touch -t 202001010101 "$d/dup"
ino_before=$(ino "$d/dup")
mt_before=$(mtime "$d/dup")
born_before=$(born "$d/dup")
report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" >/dev/null 2>&1

if [ -f "$d/dup" ] && [ "$(ino "$d/dup")" != "$ino_before" ]; then pass "apply: duplicate cloned (inode changed)"; else fail "apply: duplicate not cloned"; fi
if cmp -s "$d/canon" "$d/dup"; then pass "apply: content identical after clone"; else fail "apply: content differs after clone"; fi
assert_eq "apply: mode preserved" "$(perms "$d/dup")" "600"
assert_eq "apply: mtime preserved" "$(mtime "$d/dup")" "$mt_before"
assert_eq "apply: creation time preserved" "$(born "$d/dup")" "$born_before"
assert_eq "apply: xattr preserved" "$(xattr -p com.example.tag "$d/dup" 2>/dev/null)" "DUPVAL"
case "$(ls -le "$d/dup")" in
    *"allow read"*) pass "apply: ACL preserved (the headline guarantee)" ;;
    *) fail "apply: ACL was dropped" ;;
esac

# An ACL that denies changing the duplicate's attributes reaches the clone
# with the rest of the metadata, and then none of the duplicate's times can be
# set on it. Swapping that clone in would give the file the canonical's times
# without a word, so the file must come out with its own: left alone, or
# cloned by a root run, which the entry does not bind.
d="$WORK/meta-deny"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
touch -t 201901010101 "$d/dup"
touch -t 202001010101 "$d/dup"
chmod +a "everyone deny writeattr" "$d/dup"
times_before="$(born "$d/dup") $(mtime "$d/dup")"
ino_before=$(ino "$d/dup")
out=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$d/work" 2>"$d/err")
assert_eq "apply: an ACL denying attribute changes does not cost the file its times" \
    "$(born "$d/dup") $(mtime "$d/dup")" "$times_before"
# Without root the entry binds, so the file is left as it is, entry and all,
# and counted as protected.
# shellcheck disable=SC2012  # ls -le is how the shell reads a file's ACL
assert_eq "apply: an ACL denying attribute changes leaves the file, counted as protected" \
    "$(ino "$d/dup")|$(ls -le "$d/dup" | sed -n 2p)|$(printf '%s\n' "$out" | sed -n 1,4p)" \
    "$ino_before| 0: group:everyone deny writeattr|duplicates found by fclones: 1.0 MiB logical in 1 files
reclaimed: 0.0 B allocated (0.0 B logical) across 0 files
skipped: 1 files
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)"
# Full Disk Access cannot lift an ACL entry, so advising it would send the
# operator after a grant that changes nothing.
case "$out$(cat "$d/err")" in
    *"Full Disk Access"*) fail "apply: an ACL denying attribute changes is not put down to disk access ($out)" ;;
    *) pass "apply: an ACL denying attribute changes is not put down to disk access" ;;
esac
chmod -N "$d/dup"

# ---- dry-run changes nothing ----
d="$WORK/dry"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
ino_before=$(ino "$d/dup")
"$INJECT/snapshot" "$d" >"$WORK/dry.before"
report "$d/canon" "$d/dup" | "$ENGINE" apply >/dev/null 2>&1
assert_eq "dry-run: nothing changed (inode stable)" "$(ino "$d/dup")" "$ino_before"
# Everything else an apply could change, metadata and storage included.
if "$INJECT/snapshot" "$d" | cmp -s - "$WORK/dry.before"; then
    pass "dry-run: the tree is as it was"
else
    fail "dry-run: the tree changed"
fi

# ---- fail-safe on an immutable file, and the skip names the full path ----
d="$WORK/locked"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
chflags uchg "$d/dup"
ino_before=$(ino "$d/dup")
# Capture stderr, and keep stdout (the summary) in a file: 2>&1 1>FILE inside $()
# points fd2 at the capture pipe, then sends fd1 to the file. --verbose makes the
# per-file skip line (the full-path diagnostic asserted below) reach stderr;
# without it skips are only counted in the summary.
rc=0
err=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$d/work" --verbose 2>&1 1>"$d/summary") || rc=$?
chflags nouchg "$d/dup"
if [ "$(ino "$d/dup")" = "$ino_before" ] && [ "$rc" -eq 0 ]; then
    pass "fail-safe: immutable file skipped, clean exit"
else
    fail "fail-safe: immutable file mishandled (inode changed or exit $rc)"
fi
# The skip warning must carry the FULL path, not just the basename the
# fd-relative syscalls use: on a whole-/Users run many duplicates share a
# basename, so a basename-only message cannot identify the file that failed.
case "$err" in
    *"$d/dup"*) pass "diagnostics: skip warning names the full duplicate path" ;;
    *) fail "diagnostics: skip warning lacks full path (got: $err)" ;;
esac
# A protected file is skipped before any clone is made. The clone made for a
# swap takes the duplicate's metadata, flags and ACL included, and a clone of the
# canonical takes its flags, so a clone made first would be refused its removal
# by the same protection, leaving one in the work directory every run.
case "$err" in
    *"$d/dup: immutable or undeletable; skipped without cloning"*) pass "fail-safe: an immutable duplicate is skipped with its reason" ;;
    *) fail "fail-safe: an immutable duplicate was not skipped with its reason (got: $err)" ;;
esac
assert_eq "fail-safe: an immutable duplicate leaves no clone behind" "$(find "$d/work" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"
# The default summary counts it as protected, with that reason.
protected_label="  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)"
summary_has_protected() { # summary_has_protected FILE  ->  one protected skip, with its reason
    grep -qxF "skipped: 1 files" "$1" && grep -qxF -- "$protected_label" "$1"
}
if summary_has_protected "$d/summary"; then
    pass "fail-safe: the summary counts an immutable duplicate as protected"
else
    fail "fail-safe: the summary does not count an immutable duplicate as protected (got: $(cat "$d/summary"))"
fi
# The deny entry is second, behind a harmless allow entry, so a check that read
# only the first entry would miss it.
d="$WORK/deny-delete"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
chmod +a "everyone allow read" "$d/dup"
chmod +a# 1 "everyone deny delete" "$d/dup"
ino_before=$(ino "$d/dup")
report "$d/canon" "$d/dup" | "$ENGINE" apply >"$d/dry" 2>/dev/null
if grep -q "would clone" "$d/dry"; then
    fail "fail-safe: the dry-run plans a clone of a deny-delete duplicate (got: $(cat "$d/dry"))"
elif summary_has_protected "$d/dry"; then
    pass "fail-safe: the dry-run leaves a deny-delete duplicate out of its plan, counted as protected"
else
    fail "fail-safe: the dry-run does not count a deny-delete duplicate as protected (got: $(cat "$d/dry"))"
fi
rc=0
err=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$d/work" --verbose 2>&1 1>"$d/summary") || rc=$?
# shellcheck disable=SC2012  # ls -le is how the shell reads a file's ACL
acl_after=$(ls -le "$d/dup" | tail -n +2)
chmod -N "$d/dup"
assert_eq "fail-safe: a deny-delete duplicate is left as it is" "$rc:$(ino "$d/dup")" "0:$ino_before"
case "$err" in
    *"$d/dup: an ACL entry denies deleting it; skipped without cloning"*) pass "fail-safe: a deny-delete duplicate is skipped with its reason" ;;
    *) fail "fail-safe: a deny-delete duplicate was not skipped with its reason (got: $err)" ;;
esac
case "$acl_after" in
    *"deny delete"*) pass "fail-safe: a deny-delete duplicate keeps its ACL" ;;
    *) fail "fail-safe: a deny-delete duplicate lost its ACL (got: $acl_after)" ;;
esac
assert_eq "fail-safe: a deny-delete duplicate leaves no clone behind" "$(find "$d/work" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"
if summary_has_protected "$d/summary"; then
    pass "fail-safe: the summary counts a deny-delete duplicate as protected"
else
    fail "fail-safe: the summary does not count a deny-delete duplicate as protected (got: $(cat "$d/summary"))"
fi
d="$WORK/locked-canonical"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
chflags uchg "$d/canon"
ino_before=$(ino "$d/dup")
rc=0
err=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$d/work" --verbose 2>&1 1>"$d/summary") || rc=$?
chflags nouchg "$d/canon"
assert_eq "fail-safe: a group with an immutable canonical is left as it is" "$rc:$(ino "$d/dup")" "0:$ino_before"
case "$err" in
    *"$d/dup: its canonical $d/canon is immutable or undeletable; skipped without cloning"*) pass "fail-safe: a group with an immutable canonical is skipped with its reason" ;;
    *) fail "fail-safe: a group with an immutable canonical was not skipped with its reason (got: $err)" ;;
esac
assert_eq "fail-safe: an immutable canonical leaves no clone behind" "$(find "$d/work" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"
if summary_has_protected "$d/summary"; then
    pass "fail-safe: the summary counts a duplicate of an immutable canonical as protected"
else
    fail "fail-safe: the summary does not count a duplicate of an immutable canonical as protected (got: $(cat "$d/summary"))"
fi
# Storage a pair already shares is still reported when a member is locked
# afterwards: protection only stops a new clone, it does not unshare anything.
d="$WORK/locked-shared"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp -c "$d/canon" "$d/dup"
chflags uchg "$d/dup"
dry=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
chflags nouchg "$d/dup"
case "$dry" in
    *"already saved by earlier clones: 1.0 MiB allocated (1.0 MiB logical) across 1 files"*) pass "fail-safe: a locked member of a shared pair still counts as already saved" ;;
    *) fail "fail-safe: a locked member of a shared pair lost its already-saved count (got: $dry)" ;;
esac
chflags uchg "$d/canon"
dry=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
chflags nouchg "$d/canon"
case "$dry" in
    *"already saved by earlier clones: 1.0 MiB allocated (1.0 MiB logical) across 1 files"*) pass "fail-safe: a shared pair with a locked canonical still counts as already saved" ;;
    *) fail "fail-safe: a shared pair with a locked canonical lost its already-saved count (got: $dry)" ;;
esac

# ---- false-equal guard -- same size, different bytes, must NOT clone ----
d="$WORK/falseeq"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
head -c 1048576 /dev/urandom >"$d/dup" # same size, different content
ino_before=$(ino "$d/dup")
sum_before=$(shasum "$d/dup" | cut -d' ' -f1)
report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" >/dev/null 2>&1
if [ "$(ino "$d/dup")" = "$ino_before" ] && [ "$(shasum "$d/dup" | cut -d' ' -f1)" = "$sum_before" ]; then
    pass "verify: mismatched content left untouched"
else
    fail "verify: clobbered a file whose content did not match"
fi

# ---- the removed verification bypass is rejected before it can act ----
# The byte re-compare is the live-data safety boundary. A stale bypass spelling
# must fail closed at both entrypoints and leave mismatched files untouched.
d="$WORK/removed-noverify"
mkdir "$d"
head -c 4096 /dev/urandom >"$d/canon"
head -c 4096 /dev/urandom >"$d/dup"
sum_before=$(shasum "$d/dup" | cut -d' ' -f1)
rc=0
report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" --no-verify >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ "$(shasum "$d/dup" | cut -d' ' -f1)" = "$sum_before" ]; then
    pass "verify: engine rejects removed bypass before touching mismatched bytes"
else
    fail "verify: engine accepted removed bypass or modified mismatched bytes (rc=$rc)"
fi
rc=0
"$SCRIPT" --no-verify --scope "$d" --min 1 >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ "$(shasum "$d/dup" | cut -d' ' -f1)" = "$sum_before" ]; then
    pass "verify: wrapper rejects removed bypass before touching mismatched bytes"
else
    fail "verify: wrapper accepted removed bypass or modified mismatched bytes (rc=$rc)"
fi

# ---- the /Users-not-/ guard refuses whole-machine roots ----
# (the guard runs before the fclones check, so this needs no fclones on PATH)
# A case variant names the same directory on a case-insensitive volume, so the
# guard has to match it by identity; on a case-sensitive one the variant does not
# exist and there is nothing to refuse. PATH leaves out fclones, so a guard that
# regresses stops at the missing scanner instead of scanning the machine.
for root in / /System /System/Volumes/Data /system/volumes/data /SYSTEM; do
    case "$root" in
        /system/* | /SYSTEM) [ -d "$root" ] || continue ;;
    esac
    rc=0
    err=$(PATH=/usr/bin:/bin "$SCRIPT" --scope "$root" 2>&1 >/dev/null) || rc=$?
    case "$rc:$err" in
        0:*) fail "guard: did not refuse --scope $root" ;;
        *"refusing to dedupe"*) pass "guard: refuses --scope $root" ;;
        *) fail "guard: --scope $root failed for another reason (got: $err)" ;;
    esac
done

# ---- privileged ops are fd-anchored, so a swapped parent directory
# cannot redirect the clone (root symlink/TOCTOU privilege-escalation guard) ----
# clonefile follows symlinks in the destination *path*, so doing the
# clone/rename by path in a user-writable directory lets a local user who owns
# that directory swap it for a symlink mid-apply and redirect a root clone into
# an arbitrary same-volume location. The engine pins the duplicate's parent by
# fd and uses fclonefileat/openat/renameatx_np; the swap below must NOT redirect the
# write into the attacker's directory.
# test_apply_swap.sh holds this case ("anchor: ..."): it needs the moment
# just after the engine opened the parent, which only a hook can reach.

# ---- a symlink in an INTERMEDIATE path component is refused ----
# O_NOFOLLOW guards only the final component, so an attacker who owns an
# ancestor of the duplicate could swap an intermediate directory for a symlink
# to redirect where the parent fd lands. open_parent_dir uses O_NOFOLLOW_ANY,
# so a symlink anywhere in the path makes the open fail (skip) instead. The
# redirect target below EXISTS, so a final-component-only guard would wrongly
# succeed -- this distinguishes O_NOFOLLOW_ANY from plain O_NOFOLLOW.
d="$WORK/intermediate"
mkdir -p "$d/real/sub" "$d/attacker/sub"
head -c 1024 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/attacker/sub/dup"
cp "$d/canon" "$d/real/sub/dup"
mv "$d/real" "$d/real_moved"
ln -s "$d/attacker" "$d/real" # 'real' is now a symlink; real/sub resolves to attacker/sub (exists)
ino_before=$(ino "$d/attacker/sub/dup")
rc=0
err=$(report "$d/canon" "$d/real/sub/dup" | "$ENGINE" apply --apply --work-dir "$d/work" --verbose 2>&1 >/dev/null) || rc=$?
if [ "$rc:$err" = "0:checking 2 files in 1 groups...
skip $d/real/sub/dup: cannot open parent dir: $d/real/sub: Too many levels of symbolic links" ] \
    && [ "$(ino "$d/attacker/sub/dup")" = "$ino_before" ] && [ "$(ls -A "$d/attacker/sub")" = dup ]; then
    pass "path: intermediate symlink component is refused (O_NOFOLLOW_ANY)"
else
    fail "path: intermediate symlink component not refused (rc=$rc, got: $err)"
fi

# ---- an fd-relative open refuses a symlink in the final component ----
# test_file_ops.sh holds this case ("open: refuses a symlink at the name").

# ---- a symlink in the clone SOURCE path is refused ----
# The clone must refuse a symlinked source path -- otherwise a local user who
# owns an ancestor of the canonical could race in an intermediate symlink and
# have root clone an arbitrary same-volume file (e.g. a root-only secret) into
# a file they own.
# The canonical's open, with O_NOFOLLOW_ANY, must fail (skip), and the clone,
# made only from that open, never happen, leaving the duplicate untouched.
# The redirect target exists, so a final-only guard would clone it.
d="$WORK/srcsym"
mkdir -p "$d/realsrc" "$d/secret" "$d/dest"
head -c 2048 /dev/urandom >"$d/secret/canon" # stands in for a root-only file
# The duplicate holds the secret's bytes, as fclones would only group them
# so, and the byte compare passes; only the open's refusal stops the swap.
cat "$d/secret/canon" >"$d/dest/dup"
ln -s "$d/secret" "$d/realsrc/link" # canonical path traverses this symlink
dup_before=$(shasum "$d/dest/dup" | cut -d' ' -f1)
ino_before=$(ino "$d/dest/dup")
rc=0
out=$(report "$d/realsrc/link/canon" "$d/dest/dup" | "$ENGINE" apply --apply --work-dir "$d/work" 2>/dev/null) || rc=$?
dup_after=$(shasum "$d/dest/dup" | cut -d' ' -f1)
if [ "$rc" -eq 0 ] && [ "$dup_before" = "$dup_after" ] && [ "$(ino "$d/dest/dup")" = "$ino_before" ] \
    && [ "$(printf '%s\n' "$out" | sed -n 1,4p)" = "duplicates found by fclones: 2.0 KiB logical in 1 files
reclaimed: 0.0 B allocated (0.0 B logical) across 0 files
skipped: 1 files
  1  reached through a symlinked path component" ]; then
    pass "source: symlinked clone-source path is refused (O_NOFOLLOW_ANY on the canonical's open)"
else
    fail "source: symlinked source not refused (rc=$rc, dup changed: $([ "$dup_before" = "$dup_after" ] && echo no || echo yes), got: $out)"
fi

# ---- a canonical that is itself a symlink is never cloned from ----
# Distinct from the intermediate-component case: here canonical *itself* is the
# symlink. The apply passes over anything its lstat does not show as a regular
# file, so the group has one file left and nothing is planned. Should the name
# become a symlink after that look, the canonical's open refuses it before
# the clone: test_file_ops.sh's "clone: refuses a source that is a symlink".
d="$WORK/srcfinal"
mkdir -p "$d/secret" "$d/dest"
head -c 2048 /dev/urandom >"$d/secret/realcanon" # the file the symlink points at
cat "$d/secret/realcanon" >"$d/dest/dup"
ln -s "$d/secret/realcanon" "$d/canon_link" # canonical's final component is a symlink
dup_before=$(shasum "$d/dest/dup" | cut -d' ' -f1)
ino_before=$(ino "$d/dest/dup")
rc=0
out=$(report "$d/canon_link" "$d/dest/dup" | "$ENGINE" apply --apply --work-dir "$d/work" 2>/dev/null) || rc=$?
dup_after=$(shasum "$d/dest/dup" | cut -d' ' -f1)
if [ "$rc" -eq 0 ] && [ "$dup_before" = "$dup_after" ] && [ "$(ino "$d/dest/dup")" = "$ino_before" ] \
    && [ "$out" = "duplicates found by fclones: $(stat -f %z "$d/canon_link").0 B logical in 1 files
reclaimed: 0.0 B allocated (0.0 B logical) across 0 files" ]; then
    pass "source: a canonical that is a symlink is passed over, and the duplicate left"
else
    fail "source: a canonical that is a symlink was not passed over (rc=$rc, got: $out)"
fi

# ---- a hard-linked duplicate is left intact (never break hard links) --
# A duplicate that is also hard-linked to a path outside its group must NOT be
# cloned: cloning would break the hard link (splitting one inode into two
# independent files) and reclaim nothing, since the other link still pins the
# inode's blocks. The dry-run projection must skip it too, so it matches apply --
# otherwise the dry run promises space that --apply can never deliver.
d="$WORK/hardlink"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
ln "$d/dup" "$d/sibling" # dup now has st_nlink=2, linked to an out-of-group path
ino_before=$(ino "$d/dup")
errfile="$d/err.log"
out=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>"$errfile")
err=$(cat "$errfile")
if [ "$(ino "$d/dup")" = "$ino_before" ] && [ "$(ino "$d/dup")" = "$(ino "$d/sibling")" ]; then
    pass "hard link: linked duplicate left intact (not cloned, link preserved)"
else
    fail "hard link: linked duplicate modified (dup inode $(ino "$d/dup"), sibling $(ino "$d/sibling"))"
fi
case "$out" in
    *"across 0 files"*) pass "hard link: apply reclaim count excludes the hard-linked dup" ;;
    *) fail "hard link: apply counted a hard-linked dup (got: $out)" ;;
esac
# Default output summarizes skips by reason on stdout and streams nothing
# per-file to stderr; --verbose (exercised by the fail-safe case) is what
# restores the per-file line.
case "$out" in
    *"hard-linked elsewhere"*) pass "hard link: skip counted in the summary breakdown" ;;
    *) fail "hard link: skip not summarized (got: $out)" ;;
esac
case "$err" in
    *"skip "*) fail "hard link: per-file skip leaked to stderr without --verbose (got: $err)" ;;
    *) pass "hard link: per-file skip suppressed by default (summarized, not streamed)" ;;
esac
# Dry-run must make the same projection, not over-promise reclaimable space.
dry=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
case "$dry" in
    *"across 0 files"*) pass "hard link: dry-run projection also excludes it" ;;
    *) fail "hard link: dry-run over-counted a hard-linked dup (got: $dry)" ;;
esac

# ---- a permission-denied skip is bucketed as such, and the summary advises
# granting Full Disk Access -- the one skip reason a user can act on. A directory
# with no permissions stands in for a TCC-protected folder the run cannot read:
# the duplicate beneath it must be left untouched and surfaced as a permission
# skip, not a per-file warning. (Non-root, like the rest of this suite -- root
# would bypass the mode bits.) ----
d="$WORK/perm"
mkdir "$d" "$d/locked"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/locked/dup"
ino_before=$(ino "$d/locked/dup")
chmod 000 "$d/locked" # no search/read -> the engine cannot reach the dup
out=$(report "$d/canon" "$d/locked/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>"$d/err")
chmod 755 "$d/locked" # restore before asserting (and so cleanup can recurse)
assert_eq "permission: unreadable duplicate left untouched" "$(ino "$d/locked/dup")" "$ino_before"
# Without --verbose the skip is counted, not written per file.
assert_eq "permission: no per-file line without --verbose" "$(cat "$d/err")" "checking 2 files in 1 groups..."
case "$out" in
    *"unreadable (privacy protection or permissions)"*) pass "permission: skip bucketed as a permission denial" ;;
    *) fail "permission: skip not bucketed as permission (got: $out)" ;;
esac
case "$out" in
    *"Full Disk Access"*) pass "permission: summary advises granting Full Disk Access" ;;
    *) fail "permission: summary missing the Full Disk Access advice (got: $out)" ;;
esac

# ---- scan-time permission denials from fclones are folded into one counted note
# with Full Disk Access advice, not streamed per-folder; --verbose restores the
# raw fclones lines. This is the OTHER permission layer from the engine case above
# and the common one: fclones fails at readdir on an unreadable folder (a
# TCC-protected folder on a run without Full Disk Access), so those paths never
# enter the JSON -- the wrapper, not the engine, must summarize them. A real
# duplicate pair sits alongside so the run still has work to report. Needs real
# fclones. (Non-root, like the rest of the suite -- root bypasses the mode bits.) -
d="$WORK/scanperm"
mkdir -p "$d/scope/readable" "$d/scope/denied"
head -c 1048576 /dev/urandom >"$d/scope/readable/canon"
cp "$d/scope/readable/canon" "$d/scope/readable/dup"
printf 'unreadable\n' >"$d/scope/denied/x"
chmod 000 "$d/scope/denied" # fclones cannot readdir this -> scan-time denial
err=$("$SCRIPT" --scope "$d/scope" --min 1 2>&1 >/dev/null)
verbose_err=$("$SCRIPT" --scope "$d/scope" --min 1 --verbose 2>&1 >/dev/null)
chmod 755 "$d/scope/denied" # restore before asserting (and so cleanup can recurse)
# Default: the raw per-folder "Permission denied" line is suppressed...
case "$err" in
    *"Permission denied"*) fail "scan-perm: raw fclones permission line leaked without --verbose (got: $err)" ;;
    *) pass "scan-perm: raw per-folder denial suppressed by default" ;;
esac
# ...and replaced by one counted note that advises granting Full Disk Access.
case "$err" in
    *"could not be read"*"Full Disk Access"*) pass "scan-perm: denials summarized with Full Disk Access advice" ;;
    *) fail "scan-perm: summarized denial note/advice missing (got: $err)" ;;
esac
# --verbose surfaces the raw fclones diagnostic for debugging.
case "$verbose_err" in
    *"Permission denied"*) pass "scan-perm: --verbose restores the raw fclones permission line" ;;
    *) fail "scan-perm: --verbose did not surface the raw fclones line (got: $verbose_err)" ;;
esac

# ---- a hard fclones failure (non-zero exit) is surfaced and propagated, never
# swallowed behind the permission summary. Capturing fclones' stderr to fold the
# denial noise must not also hide a real failure (bad args, crash): stub fclones
# to fail with a diagnostic on stderr; the wrapper must replay that diagnostic and
# exit non-zero, not print a clean summary. ----
d="$WORK/fcfail"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
echo "fclones: error: something broke" >&2
exit 2
EOF
chmod +x "$d/bin/fclones"
rc=0
err=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
if [ "$rc" -ne 0 ]; then pass "fcfail: wrapper propagates a non-zero fclones exit"; else fail "fcfail: wrapper swallowed a fclones failure (rc=0)"; fi
case "$err" in
    *"something broke"*) pass "fcfail: fclones' own diagnostic is surfaced, not hidden by the summary" ;;
    *) fail "fcfail: fclones diagnostic lost (got: $err)" ;;
esac

# ---- --exclude globs reach fclones intact (no word-split, no globbing) --
# The wrapper builds fclones's argument vector. An exclude glob with a space
# (e.g. "Application Support") must arrive as ONE argument, and a glob such as
# *.log must be passed literally, not expanded against the cwd. We stub fclones
# to record its argv and emit an empty report (so the real wrapper runs end to
# end through the real engine), invoke it from a cwd that contains a file the
# glob would match, and assert both excludes survived whole.
d="$WORK/excludes"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
touch "$d/scope/decoy.log" # *.log would expand to this if globbed in the cwd
(cd "$d/scope" && PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" \
    --exclude "App Support" --exclude '*.log') >/dev/null 2>&1 || true
if grep -qxF 'App Support' "$d/argv" 2>/dev/null; then
    pass "excludes: a glob with spaces survives as a single fclones argument"
else
    fail "excludes: spaced glob was split (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi
if grep -qxF '*.log' "$d/argv" 2>/dev/null; then
    pass "excludes: a glob is passed literally, not expanded against the cwd"
else
    fail "excludes: glob was expanded against the cwd (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi

# Pin the documented recursive example against real fclones in both scan paths.
# Separate pairs catch a regression that misses either the root or a subdirectory.
d="$WORK/exclude-recursive"
mkdir -p "$d/cwd" "$d/scope/nested"
printf 'root disk image\n' >"$d/scope/root-a.iso"
cp "$d/scope/root-a.iso" "$d/scope/root-b.iso"
printf 'nested disk image\n' >"$d/scope/nested/nested-a.iso"
cp "$d/scope/nested/nested-a.iso" "$d/scope/nested/nested-b.iso"
printf 'other file\n' >"$d/scope/keep-a"
cp "$d/scope/keep-a" "$d/scope/keep-b"
cp -c "$d/scope/keep-a" "$d/scope/keep-c" # force the default scan through fclones --stdin
for option in '' --no-prefilter; do
    set -- --scope "$d/scope" --min 1 --no-cache
    if [ -n "$option" ]; then
        set -- "$@" "$option"
    fi
    out=$(cd "$d/cwd" && "$SCRIPT" "$@" --exclude='**/*.iso' 2>/dev/null)
    case "$out" in
        *"would clone "*".iso"*) fail "excludes: the recursive glob left an ISO in the plan ($option)" ;;
        *"would clone "*"keep-a"*"keep-b"*) pass "excludes: the recursive glob excludes root and nested ISOs ($option)" ;;
        *) fail "excludes: the duplicate control files did not reach the plan ($option)" ;;
    esac
    if [ -z "$option" ]; then
        case "$out" in
            *"not re-hashed:"*) ;;
            *) fail "excludes: the prefiltered scan did not withhold the existing clone" ;;
        esac
    fi
done

# ---- install-daily.sh --exclude reaches fclones through the installed job ----
# The installer writes each --exclude into the launchd job's ProgramArguments,
# and the job's wrapper hands it on to fclones. A glob broken on the way - split
# at a space, expanded against the cwd, or mangled by the plist's XML escaping
# (&) - silently scans the tree it was meant to leave alone, every night. Render
# the job with --print, check it is a plist launchd can load, then run its exact
# argv with fclones stubbed to record its own argv and pmset stubbed to report AC
# (so --require-ac lets the run through), and assert every glob arrived whole.
d="$WORK/install-excludes"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
cat >"$d/bin/pmset" <<'EOF'
#!/bin/sh
echo "Now drawing from 'AC Power'"
EOF
chmod +x "$d/bin/fclones" "$d/bin/pmset"
touch "$d/scope/decoy.log" # *.log would expand to this if globbed in the cwd
rc=0
"$TREE/install-daily.sh" --print --scope "$d/scope" \
    --exclude 'App Support/**' --exclude '*.log' --exclude='R&D/**' >"$d/job.plist" || rc=$?
assert_eq "install excludes: --print accepts both --exclude spellings" "$rc" "0"
if plutil -lint "$d/job.plist" >/dev/null 2>&1; then
    pass "install excludes: the rendered job is a valid plist"
else
    fail "install excludes: the rendered job is not a valid plist"
fi
# An unexpected key changes the job's environment regardless of its value.
assert_eq "user preview: PATH and the log are the only environment settings" \
    "$(plutil -extract EnvironmentVariables raw -expect dictionary -o - "$d/job.plist" | LC_ALL=C sort)" \
    "APFS_DEDUPE_LOGFILE
PATH"
# A subshell, so rebuilding the job's argv in "$@" leaves the script's own alone.
(
    i=0
    set --
    while arg=$(plutil -extract "ProgramArguments.$i" raw -o - "$d/job.plist" 2>/dev/null); do
        set -- "$@" "$arg"
        i=$((i + 1))
    done
    cd "$d/scope" && PATH="$d/bin:$PATH" "$@"
) >/dev/null 2>&1 || true
for glob in 'App Support/**' '*.log' 'R&D/**'; do
    if grep -qxF -- "$glob" "$d/argv" 2>/dev/null; then
        pass "install excludes: '$glob' reaches fclones as one literal argument"
    else
        fail "install excludes: '$glob' did not reach fclones whole (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
    fi
done

# A preview is the same preflight a scheduled apply must pass before launchd
# receives it, and lets the tests exercise rejection without installing a job.
# Check the OS floor directly because the installer must use Apple's
# version command even when tool directories are on its PATH.
# shellcheck source=lib/macos_version.sh
. "$TREE/lib/macos_version.sh"
for unsupported in 14.7 unknown; do
    if macos_supported "$unsupported"; then
        fail "install preflight: the macOS floor accepts $unsupported"
    else
        pass "install preflight: the macOS floor rejects $unsupported"
    fi
done
if macos_supported 15.0; then
    pass "install preflight: the macOS floor accepts 15.0"
else
    fail "install preflight: the macOS floor rejects 15.0"
fi

d="$WORK/install-requirements"
mkdir -p "$d/scope" "$d/bin"
expect_unschedulable() {
    reason=$1
    shift
    rc=0
    diagnostic=$("$@" 2>&1 >"$d/refused.plist") || rc=$?
    if [ "$rc" -ne 0 ] && [ ! -s "$d/refused.plist" ]; then
        case "$diagnostic" in
            *"$reason"*) pass "install preflight: refuses $reason" ;;
            *) fail "install preflight: wrong diagnostic for $reason ($diagnostic)" ;;
        esac
    else
        fail "install preflight: generated a job for $reason (rc=$rc, $diagnostic)"
    fi
}

expect_unschedulable 'fclones' env PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    APFS_DEDUPE_BREW_BINS="$d/no-brew" \
    "$TREE/install-daily.sh" --print --scope "$d/scope"

# A preview should name the protected copy launchd will use. The source is
# deliberately somewhere else so a plist tied to this checkout or Homebrew
# fails the test, and the rotation rule is checked separately from the XML.
mkdir -p "$d/first" "$d/second"
ln -s /usr/bin/true "$d/first/fclones"
ln -s /usr/bin/false "$d/second/fclones"
runtime="/Library/Application Support/apfs-dedupe"
if env -u APFS_DEDUPE_FCLONES APFS_DEDUPE_BREW_BINS="$d/first $d/second" \
    "$TREE/install-daily.sh" --system --print --scope "$d/scope" >"$d/preview" 2>"$d/scanner"; then
    sed -n '1,/<\/plist>/p' "$d/preview" >"$d/daemon.plist"
    if plutil -lint "$d/daemon.plist" >/dev/null 2>&1; then
        pass "system preview: the rendered job is a valid plist"
    else
        fail "system preview: the rendered job is not a valid plist"
    fi
    assert_eq "system preview: launchd runs via the system shell" \
        "$(plutil -extract ProgramArguments.0 raw -o - "$d/daemon.plist")" "/bin/sh"
    assert_eq "system preview: the wrapper runs from the installed directory" \
        "$(plutil -extract ProgramArguments.1 raw -o - "$d/daemon.plist")" "$runtime/apfs-dedupe.sh"
    assert_eq "system preview: the scanner runs from the installed directory" \
        "$(plutil -extract EnvironmentVariables.APFS_DEDUPE_FCLONES raw -o - "$d/daemon.plist")" "$runtime/bin/fclones"
    assert_eq "system preview: the job uses the system PATH" \
        "$(plutil -extract EnvironmentVariables.PATH raw -o - "$d/daemon.plist")" "/usr/bin:/bin:/usr/sbin:/sbin"
    # Read the keys to catch stale settings regardless of their values.
    assert_eq "system preview: PATH and fclones are the only environment settings" \
        "$(plutil -extract EnvironmentVariables raw -expect dictionary -o - "$d/daemon.plist" | LC_ALL=C sort)" \
        "APFS_DEDUPE_FCLONES
PATH"
    assert_eq "system preview: uses the first Homebrew candidate and follows its symlink" \
        "$(cat "$d/scanner")" "fclones source: /usr/bin/true"
    if grep -qxF '/Library/Logs/apfs-dedupe.log  root:wheel  600  7  1024  *  NZ' "$d/preview"; then
        pass "system preview: the rotation rule bounds the log and keeps archives private"
    else
        fail "system preview: the rotation rule is missing or changed"
    fi
else
    fail "system preview: preflight failed ($(cat "$d/scanner"))"
fi

# A directory without a scanner must not mask a later Homebrew candidate.
rc=0
chosen=$(env -u APFS_DEDUPE_FCLONES APFS_DEDUPE_BREW_BINS="$d/no-brew $d/second" \
    "$TREE/install-daily.sh" --system --print --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
assert_eq "system scanner: skips a Homebrew prefix without a scanner" \
    "$rc:$chosen" "0:fclones source: /usr/bin/false"

# An explicit choice must beat the package search, and a broken pin must
# refuse the install instead of silently substituting a different executable.
rc=0
chosen=$(APFS_DEDUPE_FCLONES="$d/second/fclones" APFS_DEDUPE_BREW_BINS="$d/first" \
    "$TREE/install-daily.sh" --system --print --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
assert_eq "system scanner: an explicit symlink overrides the Homebrew candidate" \
    "$rc:$chosen" "0:fclones source: /usr/bin/false"
expect_unschedulable "fclones not found or not executable at $d/missing" \
    env APFS_DEDUPE_FCLONES="$d/missing" APFS_DEDUPE_BREW_BINS="$d/first" \
    "$TREE/install-daily.sh" --system --print --scope "$d/scope"

# The system route must never choose a caller PATH binary implicitly.
expect_unschedulable "fclones not found or not executable at $d/no-brew" \
    env -u APFS_DEDUPE_FCLONES PATH="$d/first:$PATH" APFS_DEDUPE_BREW_BINS="$d/no-brew" \
    "$TREE/install-daily.sh" --system --print --scope "$d/scope"

# Pasting the hint from a different directory must still find the installer.
# Use the scratch home and suppress launchctl so the real agent is untouched.
installer_dir="$d/Operator's \$App Support"
mkdir "$installer_dir"
cp "$TREE/install-daily.sh" "$installer_dir/"
ln -s "$TREE/lib" "$TREE/apfs-dedupe.sh" "$installer_dir/"
cat >"$d/bin/launchctl" <<'SH'
#!/bin/sh
set -eu
case "$1" in
    print) exit 113 ;;
esac
SH
chmod +x "$d/bin/launchctl"
plist="$HOME/Library/LaunchAgents/com.curlewlabs.apfs-dedupe.daily.plist"
if install_output=$(cd "$d" && PATH="$d/bin:$PATH" "${installer_dir##*/}/install-daily.sh" --scope "$d/scope") \
    && [ -f "$plist" ] \
    && remove_command=$(printf '%s\n' "$install_output" | sed -n 's/^Remove with: //p') \
    && PATH="$d/bin:$PATH" /bin/sh -c "$remove_command" >/dev/null \
    && [ ! -e "$plist" ]; then
    pass "install hint: the pasted command removes the job from a path with shell metacharacters"
else
    fail "install hint: the pasted command did not remove the job (got: $install_output)"
fi

# Package directories belong on the scanner's PATH, but cannot supply
# the command that decides whether an apply is safe on this version of macOS.
cat >"$d/bin/sw_vers" <<EOF
#!/bin/sh
: >"$d/sw-vers-ran"
printf '%s\n' 14.7
EOF
chmod +x "$d/bin/sw_vers"
if PATH="$d/bin:$PATH" APFS_DEDUPE_BREW_BINS="$d/bin" \
    "$TREE/install-daily.sh" --print --scope "$d/scope" >"$d/job.plist" && [ ! -e "$d/sw-vers-ran" ]; then
    recorded_path=$(plutil -extract EnvironmentVariables.PATH raw -o - "$d/job.plist")
    case ":$recorded_path:" in
        *":$d/bin:"*) pass "install preflight: ignores sw_vers from the scheduled PATH" ;;
        *) fail "install preflight: the job PATH did not contain the sw_vers fixture" ;;
    esac
else
    fail "install preflight: a PATH-provided sw_vers affected the macOS check"
fi

# The old scope must survive a refused replacement, including at the next login.
d="$WORK/install-replacement"
plist_dir="$d/home/Library/LaunchAgents"
plist="$plist_dir/com.curlewlabs.apfs-dedupe.daily.plist"
mkdir -p "$d/bin" "$d/scope" "$d/old-scope" "$plist_dir"
HOME="$d/home" "$TREE/install-daily.sh" --print --scope "$d/old-scope" >"$d/old.plist"
cat >"$d/bin/launchctl" <<EOF
#!/bin/sh
set -eu
printf '%s\n' "\$1" >>"$d/launchctl.log"
case "\$1:\$AGENT_STATE" in
    bootout:loaded | bootstrap:loaded)
        echo 'Agent is still loaded' >&2
        exit 5
        ;;
    print:invalid) exit 113 ;;
    print:delayed)
        [ ! -e "$d/printed" ] || exit 113
        : >"$d/printed"
        ;;
esac
EOF
cat >"$d/bin/plutil" <<'EOF'
#!/bin/sh
set -eu
[ "$AGENT_STATE" != invalid ] || exit 1
exec /usr/bin/plutil "$@"
EOF
chmod +x "$d/bin/launchctl" "$d/bin/plutil"
install_replacement() {
    : >"$d/launchctl.log"
    AGENT_STATE=$1 HOME="$d/home" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --scope "$d/scope"
}
assert_plist_preserved() {
    if cmp -s "$d/old.plist" "$plist"; then
        pass "install replacement: $1 preserves the installed plist"
    else
        fail "install replacement: $1 changed the installed plist"
    fi
    assert_eq "install replacement: $1 leaves no staged file" \
        "$(ls -A "$plist_dir")" "${plist##*/}"
}

cp "$d/old.plist" "$plist"
rc=0
out=$(install_replacement invalid 2>&1) || rc=$?
case "$rc:$out" in
    1:*"generated plist is invalid"*)
        if [ ! -s "$d/launchctl.log" ]; then
            pass "install replacement: a failed plist check leaves the job loaded"
        else
            fail "install replacement: failed plist check reached launchctl ($(cat "$d/launchctl.log"))"
        fi
        ;;
    *) fail "install replacement: expected a plist error (rc=$rc, got: $out)" ;;
esac
assert_plist_preserved "failed lint"

cp "$d/old.plist" "$plist"
rc=0
out=$(install_replacement loaded 2>&1) || rc=$?
case "$rc:$out" in
    1:*"could not unload "*": Agent is still loaded"*)
        assert_eq "install replacement: a failed unload does not reach bootstrap" \
            "$(cat "$d/launchctl.log")" "bootout
print"
        ;;
    *) fail "install replacement: expected an unload error (rc=$rc, got: $out)" ;;
esac
assert_plist_preserved "failed unload"

# The caller's PATH can put GNU mv ahead of the system mv that supports -h.
cat >"$d/bin/mv" <<'EOF'
#!/bin/sh
set -eu
printf '%s\n' "mv: invalid option -- 'h'" >&2
exit 1
EOF
chmod +x "$d/bin/mv"

rc=0
out=$(install_replacement delayed 2>&1) || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$plist" ] && ! cmp -s "$d/old.plist" "$plist" \
    && [ "$(cat "$d/launchctl.log")" = "bootout
print
print
bootstrap" ]; then
    pass "install replacement: waits for the agent to disappear before bootstrap"
    assert_eq "install replacement: the published agent plist has mode 644" "$(perms "$plist")" "644"
else
    fail "install replacement: did not wait for unload (rc=$rc, got: $out, calls: $(cat "$d/launchctl.log"))"
fi

# ---- the dry-run plan and the --apply audit trail go to STDOUT (so '> file'
# keeps them), and per-file --apply lines are opt-in. The dry-run plan is its
# primary output and is always on stdout. An --apply run prints only the summary
# by default -- a nightly /Users sweep clones tens of thousands of files and one
# line each would bury the log -- and restores the per-file `cloned` audit line
# under --verbose. (progress/warnings stay on stderr, dropped here with 2>/dev/null.)
d="$WORK/stdout"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
plan=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
case "$plan" in
    *"would clone "*"$d/dup"*) pass "dry-run: the plan is on stdout (captured by > file)" ;;
    *) fail "dry-run: plan missing from stdout (got: $plan)" ;;
esac
# --apply without --verbose: the per-file `cloned` line is suppressed (the log-
# volume lever) but the summary still reports the reclaim. "cloned " appears only
# in the per-file line, never the summary, so its presence here is a leak.
head -c 1048576 /dev/urandom >"$d/canon2"
cp "$d/canon2" "$d/dup2"
applied=$(report "$d/canon2" "$d/dup2" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>/dev/null)
case "$applied" in
    *"cloned "*"$d/dup2"*) fail "apply: per-file clone line leaked without --verbose (got: $applied)" ;;
    *"reclaimed: "*"across 1 files"*) pass "apply: per-file lines suppressed by default, reclaim summarized" ;;
    *) fail "apply: default output missing the reclaim summary (got: $applied)" ;;
esac
# --apply --verbose restores the per-file `cloned` audit line on stdout.
head -c 1048576 /dev/urandom >"$d/canon3"
cp "$d/canon3" "$d/dup3"
verbose_applied=$(report "$d/canon3" "$d/dup3" | "$ENGINE" apply --apply --work-dir "$WORK/.work" --verbose 2>/dev/null)
case "$verbose_applied" in
    *"cloned "*"$d/dup3"*) pass "apply: --verbose restores the per-file clone audit line on stdout" ;;
    *) fail "apply: --verbose did not record the clone on stdout (got: $verbose_applied)" ;;
esac

# ---- the wrapper consumes real fclones JSON and feeds the apply engine ----
# The direct engine cases above deliberately hand-build fclones-shaped reports so
# they can focus on apply invariants. This smoke covers the separate external
# contract: the real wrapper command, fclones JSON output, and engine stdin path
# must still compose end to end.
d="$WORK/real-fclones"
mkdir "$d"
head -c 4096 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
dry=$("$SCRIPT" --scope "$d" --min 1 2>/dev/null)
case "$dry" in
    *"would clone "*"$d/canon"*"$d/dup"* | *"would clone "*"$d/dup"*"$d/canon"*)
        pass "wrapper: real fclones dry-run reports the duplicate pair"
        ;;
    *) fail "wrapper: real fclones dry-run did not report the duplicate pair (got: $dry)" ;;
esac
# The summary leads with the files fclones considered (2: canon + dup) and the
# scan duration -- the count read by the wrapper from fclones' real scan log, the
# duration from its own timing. Pins both against the actual fclones output, so a
# future fclones that rewords that log line is caught here.
case "$dry" in
    *"scanned: 2 files in "*) pass "wrapper: summary reports files-scanned and scan duration" ;;
    *) fail "wrapper: summary missing the scanned/duration line (got: $dry)" ;;
esac
a_before=$(ino "$d/canon")
b_before=$(ino "$d/dup")
applied=$("$SCRIPT" --apply --scope "$d" --min 1 2>/dev/null)
if cmp -s "$d/canon" "$d/dup" \
    && { [ "$(ino "$d/canon")" != "$a_before" ] || [ "$(ino "$d/dup")" != "$b_before" ]; }; then
    pass "wrapper: real fclones apply preserves bytes and replaces one duplicate"
else
    fail "wrapper: real fclones apply did not clone a duplicate (got: $applied)"
fi

# Repoint opt during the AC check so an upgrade races startup itself.
d="$WORK/retargeted-wrapper"
mkdir -p "$d/bin" "$d/empty" "$d/scope"
printf 'duplicate contents\n' >"$d/scope/canon"
cp "$d/scope/canon" "$d/scope/dup"
ln -s "$TREE" "$d/opt"
ln -s "$d/empty" "$d/next"
cat >"$d/bin/pmset" <<EOF
#!/bin/sh
set -eu
mv -fh "$d/next" "$d/opt"
printf '%s\n' "Now drawing from 'AC Power'"
EOF
chmod +x "$d/bin/pmset"
rc=0
dry=$(APFS_DEDUPE_FCLONES=fclones PATH="$d/bin:$PATH" \
    "$d/opt/apfs-dedupe.sh" --require-ac --scope "$d/scope" --min 1 --no-cache 2>&1) || rc=$?
case "$rc:$dry" in
    0:*"would clone "*)
        if [ "$d/opt" -ef "$d/empty" ]; then
            pass "wrapper: a scan finishes on its original engine after opt moves"
        else
            fail "wrapper: the AC check did not move opt"
        fi
        ;;
    *) fail "wrapper: a scan lost its engine after opt moved (rc=$rc, got: $dry)" ;;
esac

# The scanner, plan, and applied replacement must agree on each path's identity.
# escaped ROOT PREFILTERED NAME DISPLAY...: the wrapper's verbose dry-run and
# apply over ROOT, with real fclones, each give a line for every NAME that
# starts with the verb, ROOT/canon and DISPLAY, the name as the plan shows
# it; the apply leaves each NAME a new file with the canonical's bytes. With
# PREFILTERED 1, each run also says the prefilter withheld one file. A name
# can hold a newline, so each pair is kept in files beside ROOT.
nl='
'
escaped() {
    root=$1
    prefiltered=$2
    shift 2
    n=0
    while [ "$#" -gt 1 ]; do
        n=$((n + 1))
        printf '%s' "$1" >"$root.name$n"
        printf '%s' "$2" >"$root.display$n"
        ino "$root/$1" >"$root.ino$n"
        shift 2
    done
    ok=1
    for verb in "would clone" cloned; do
        set -- --scope "$root" --min 1 --no-cache --verbose
        [ "$verb" = cloned ] && set -- "$@" --apply
        out=$("$SCRIPT" "$@" 2>/dev/null) || ok=0
        if [ "$prefiltered" = 1 ]; then
            case "$nl$out" in
                *"${nl}not re-hashed: 1 files"*) ;;
                *) ok=0 ;;
            esac
        fi
        i=0
        while [ "$i" -lt "$n" ]; do
            i=$((i + 1))
            case "$nl$out" in
                *"$nl$verb $root/canon -> $root/$(cat "$root.display$i")  ("*) ;;
                *) ok=0 ;;
            esac
        done
    done
    i=0
    while [ "$i" -lt "$n" ]; do
        i=$((i + 1))
        name=$(cat "$root.name$i")
        if [ "$(ino "$root/$name")" = "$(cat "$root.ino$i")" ] || ! cmp -s "$root/canon" "$root/$name"; then
            ok=0
        fi
    done
    [ "$ok" = 1 ] || printf '%s\n' "$out"
    [ "$ok" = 1 ]
}
d="$WORK/fclones-escaped"
mkdir "$d"
head -c 4096 /dev/urandom >"$d/canon"
# Each name is made by printf from its escapes; each display is the plan's
# spelling of it, a backslash for each one fclones' escaping writes.
lit_n=$(printf 'name\\nend')
newline=$(printf 'name\nend')
tab=$(printf 'name\tend')
cr=$(printf 'name\rend')
esc=$(printf 'name\033\303\251end')
for name in "$lit_n" "$newline" "$tab" "$cr" "$esc"; do
    cat "$d/canon" >"$d/$name"
done
# The withheld clone reaches the engine as a native path, while its offered
# sibling comes from scanner JSON. Both must join the independent canonical.
p="$WORK/fclones-escaped-prefilter"
mkdir "$p"
cat "$d/canon" >"$p/canon"
first=$(printf 'first\\nfile')
second=$(printf 'second\\tfile')
cat "$d/canon" >"$p/$first"
cp -c "$p/$first" "$p/$second"
if escaped "$d" 0 "$lit_n" 'name\\nend' "$newline" 'name\nend' "$tab" 'name\tend' "$cr" 'name\rend' \
    "$esc" "$(printf 'name\\x1b\303\251end')" \
    && escaped "$p" 1 "$first" 'first\\nfile' "$second" 'second\\tfile'; then
    pass "wrapper: real fclones escaped paths are reported and cloned distinctly"
else
    fail "wrapper: real fclones escaped paths were lost or conflated"
fi

# The size check counts fclones' own cache files by name (src/cache_lock.c), so
# pin those names against the real fclones: a later version that keeps its cache
# under other names would otherwise go unmeasured without a word.
names_home="$WORK/fclones-names-home"
# sled writes its first snapshot when the cache is opened again, so it runs twice.
names_rc=0
for _ in 1 2; do
    HOME="$names_home" fclones group --cache --min 1 --format json "$d" >/dev/null 2>&1 || names_rc=$?
done
names_dir="$names_home/Library/Caches/fclones"
snapshots=0
unexpected=""
have=""
for entry in "$names_dir"/* "$names_dir"/.[!.]* "$names_dir"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name=${entry##*/}
    have="$have $name"
    case "$name" in
        conf | db)
            if [ ! -f "$entry" ] || [ -L "$entry" ]; then
                unexpected="$unexpected $name"
            fi
            ;;
        blobs)
            # Counted as nothing, so it has to hold nothing.
            blobs_held=$(find "$entry" -mindepth 1 -print -quit) || blobs_held="(find failed)"
            if [ ! -d "$entry" ] || [ -L "$entry" ] || [ -n "$blobs_held" ]; then
                unexpected="$unexpected $name"
            fi
            ;;
        snap.*)
            suffix=${name#snap.}
            suffix=${suffix%.generating}
            case "$suffix" in
                # Spelled out: a range's meaning follows the locale's collation.
                *[!0123456789ABCDEF]*) hex=no ;;
                *) hex=yes ;;
            esac
            if [ "${#suffix}" -eq 16 ] && [ "$hex" = yes ] && [ -f "$entry" ] && [ ! -L "$entry" ]; then
                snapshots=$((snapshots + 1))
            else
                unexpected="$unexpected $name"
            fi
            ;;
        *) unexpected="$unexpected $name" ;;
    esac
done
if [ "$names_rc" -eq 0 ] && [ -f "$names_dir/conf" ] && [ -f "$names_dir/db" ] \
    && [ "$snapshots" -ge 1 ] && [ -z "$unexpected" ]; then
    pass "wrapper: real fclones keeps its cache in conf, db and snap.<16 hex digits>"
else
    fail "wrapper: real fclones' cache files changed (rc=$names_rc, snapshots=$snapshots, unexpected:$unexpected; have:$have)"
fi
# Clearing removes the snapshots, then db, then conf (src/cache_lock.c), which
# rests on this fclones still opening its cache with the snapshots gone, and then
# with db gone too. Pinned on copies against the real fclones, so a later version
# that cannot is noticed.
opened=""
for gone in snapshots db; do
    order_home="$WORK/fclones-order-$gone"
    mkdir -p "$order_home/Library/Caches"
    cp -Rp "$names_dir" "$order_home/Library/Caches/"
    rm -f "$order_home/Library/Caches/fclones"/snap.*
    if [ "$gone" = db ]; then
        rm -f "$order_home/Library/Caches/fclones/db"
    fi
    if HOME="$order_home" fclones group --cache --min 1 --format json "$d" >/dev/null 2>&1; then
        opened="$opened $gone"
    fi
done
assert_eq "wrapper: real fclones opens its cache at each step of the clearing order" "$opened" " snapshots db"

# ---- files-scanned is read best-effort from fclones' scan log, so it degrades
# safely. When the line the wrapper reads the count from is absent (a future
# fclones reword, a non-English locale), the count is dropped and the summary
# reports the scan duration alone -- never a wrong number, never a failure. Stub
# fclones to emit a valid report but NO "matching selection criteria" line. ----
d="$WORK/scancount"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
echo "fclones: info: a log line that is not the files-considered count" >&2
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>/dev/null)
case "$out" in
    *"scanned: "*" files in "*) fail "scancount: emitted a files count fclones never reported (got: $out)" ;;
    *"scan completed in "*) pass "scancount: unparseable files count omitted, scan duration still reported" ;;
    *) fail "scancount: scan line missing entirely (got: $out)" ;;
esac

# ---- and when fclones DOES report the count, thousands separators are stripped:
# a large count prints as "Found 1,234 ... files matching selection criteria", but
# the summary must show a clean integer. Stub fclones to emit the comma'd line. ----
d="$WORK/scancomma"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
echo "[2026-05-26 00:00:00.000] fclones:  info: Found 1,234 (5.6 GB) files matching selection criteria" >&2
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>/dev/null)
case "$out" in
    *"scanned: 1234 files in "*) pass "scancount: thousands separators stripped to a clean integer" ;;
    *) fail "scancount: comma'd files count not normalized (got: $out)" ;;
esac

# ---- sizes are formatted at the unit boundaries, incl. the GiB->TiB
# fall-through (>= 1024 GiB must stay labelled TiB -- the last unit -- not fall
# off the table). Guards the loop's terminal case; read from the summary's
# found line, which formats fclones' size and nothing else. ----
bad=""
for case in "0|0.0 B" "1023|1023.0 B" "1024|1.0 KiB" "1048576|1.0 MiB" "1073741824|1.0 GiB" \
    "1099511627776|1.0 TiB" "1125899906842624|1024.0 TiB"; do
    got=$(printf '{"header":{"stats":{"redundant_file_size":%s}},"groups":[]}' "${case%%|*}" \
        | "$ENGINE" apply 2>/dev/null | head -n1)
    [ "$got" = "duplicates found by fclones: ${case#*|} logical in ? files" ] || bad="$bad ${case%%|*}:$got"
done
assert_eq "format: size unit boundaries and the GiB->TiB fall-through" "$bad" ""

# ---- the scan time is formatted for the summary: bare seconds under a
# minute, then Mm SSs, then Hh MMm. The minute/hour rollovers are the
# boundaries worth pinning. ----
bad=""
for case in "0|0s" "5|5s" "59|59s" "60|1m00s" "61|1m01s" "599|9m59s" "3599|59m59s" "3600|1h00m" \
    "3661|1h01m"; do
    seconds=${case%%|*}
    got=$(printf '{"groups":[]}' | "$ENGINE" apply --scan-seconds "$seconds" 2>/dev/null | head -n1)
    [ "$got" = "scan completed in ${case#*|}" ] || bad="$bad ${case%%|*}:$got"
done
assert_eq "format: scan time seconds/minutes/hours boundaries" "$bad" ""

# ---- a duplicate already cloned on an earlier run is detected via its
# physical extent and left untouched -- not re-cloned -- with its space reported
# as already-saved, in apply and dry-run alike (via F_LOG2PHYS_EXT). This
# is the whole point of the re-run check: a second sweep must reclaim nothing
# new and must not churn the inode, and the dry-run must project the same so it
# never promises space a real re-run can't deliver. macOS `cp` (no -c) makes an
# independent copy, so the FIRST run genuinely clones -- guarding against a
# false positive that would skip fresh duplicates. ----
d="$WORK/alreadyshared"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"
cp "$d/canon" "$d/dup"
ino0=$(ino "$d/dup")
out1=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>/dev/null)
ino1=$(ino "$d/dup")
assert_eq "already-shared: the first run replaced the duplicate" "$([ "$ino1" != "$ino0" ] && echo replaced)" replaced
case "$out1" in
    *"already saved"*) fail "already-shared: first run wrongly flagged a fresh copy as already-shared (got: $out1)" ;;
    *"reclaimed: 1.0 MiB allocated (1.0 MiB logical) across 1 files"*) pass "already-shared: first run clones a fresh duplicate (no false positive)" ;;
    *) fail "already-shared: first run did not clone (got: $out1)" ;;
esac
# Second apply: dup now shares canon's extents. Skip it (inode stable), reclaim
# nothing, report the space as already saved.
out2=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>/dev/null)
assert_eq "already-shared: re-run does not re-clone (inode stable)" "$(ino "$d/dup")" "$ino1"
case "$out2" in
    *"already saved by earlier clones: 1.0 MiB allocated (1.0 MiB logical) across 1 files"*) pass "already-shared: re-run reports space already saved" ;;
    *) fail "already-shared: re-run missed the already-saved report (got: $out2)" ;;
esac
case "$out2" in
    *"reclaimed: 0.0 B allocated (0.0 B logical) across 0 files"*) pass "already-shared: re-run reclaims nothing new" ;;
    *) fail "already-shared: re-run double-counted the reclaim (got: $out2)" ;;
esac
# Dry-run on the already-cloned pair: same projection, so it doesn't over-promise.
dry=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
case "$dry" in
    *"already saved by earlier clones: 1.0 MiB allocated (1.0 MiB logical) across 1 files"*) pass "already-shared: dry-run reports space already saved" ;;
    *) fail "already-shared: dry-run missed the already-saved report (got: $dry)" ;;
esac
case "$dry" in
    *"would reclaim: 0.0 B allocated (0.0 B logical) across 0 files"*) pass "already-shared: dry-run projects ~0 further reclaimable" ;;
    *) fail "already-shared: dry-run over-projected reclaimable space (got: $dry)" ;;
esac

# ---- sparse files report allocated reclaim separately from logical bytes ----
# A sparse duplicate can have a large logical size while holding no allocated
# blocks. Counting only st_size would make the primary reclaim figure look like
# disk space that never existed, so the summary must lead with allocated bytes
# and keep the fclones/logical byte count as secondary context. The canonical is
# dense so the all-hole duplicate's map differs from it -- a would-clone, not the
# identical-map already-shared case the next test covers.
d="$WORK/sparse"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/canon"                          # dense 1 MiB canonical
dd if=/dev/zero of="$d/dup" bs=1 count=0 seek=1048576 2>/dev/null # all-hole dup: 1 MiB logical, 0 blocks
dry=$(report "$d/canon" "$d/dup" | "$ENGINE" apply 2>/dev/null)
case "$dry" in
    *"would reclaim: 0.0 B allocated (1.0 MiB logical) across 1 files"*) pass "accounting: sparse duplicate reports allocated bytes before logical bytes" ;;
    *) fail "accounting: sparse duplicate over-reported physical reclaim (got: $dry)" ;;
esac

# ---- a partially-shared file is never trusted as already-shared
# (regression guard for the partial-share false-positive). A clone whose later
# range is CoW-broken by an identical-bytes rewrite shares its FIRST extent but
# has a private rewritten extent, yet stays byte-identical -- so fclones still
# groups it. Trusting that would skip it forever and over-report its full size as
# saved. The engine compares the FULL extent map, so the diverged extent makes
# `multi`'s map differ from the original's: a mismatch it clones (re-sharing the
# broken range), never a trusted already-shared. ----
d="$WORK/partialshare"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/single" # extents as the allocator gives them
cp -c "$d/single" "$d/multi"              # full clone, then...
# ...CoW-break an interior block with its OWN bytes: identical bytes back ->
# CoW break, still byte-identical.
dd if="$d/multi" of="$d/multi" bs=4096 skip=128 seek=128 count=1 conv=notrunc 2>/dev/null
sync
if cmp -s "$d/single" "$d/multi"; then
    pass "partial-share: identical-bytes rewrite keeps the file byte-identical (so fclones still groups it)"
else
    fail "partial-share: rewrite changed bytes -- test premise invalid"
fi
# A multi-extent file maps cleanly (not "unknown"), but the diverged extent
# gives `multi` a different map than `single`, so the engine sees a mismatch
# and plans to clone it rather than trusting it as already-shared. How many
# extents `single` gets depends on what else is writing to the volume, so
# any count above one stands for a clean multi-extent map.
maps="$("$INJECT/fileops" extents "$d/multi")|$("$INJECT/fileops" shares "$d/single" "$d/multi")"
case $maps in
    "ok "[2-9]"|"* | "ok "[1-9][0-9]*"|"*) maps="ok several|${maps#*|}" ;;
esac
plan=$(report "$d/single" "$d/multi" | "$ENGINE" apply 2>/dev/null)
if [ "$maps|$plan" = "ok several|ok separate|would clone $d/single -> $d/multi  (1.0 MiB allocated (1.0 MiB logical))
duplicates found by fclones: 1.0 MiB logical in 1 files
would reclaim: 1.0 MiB allocated (1.0 MiB logical) across 1 files" ]; then
    pass "partial-share: a partially CoW-broken clone has a divergent map (mismatch -> cloned, not trusted)"
else
    fail "partial-share: partial clone wrongly matched (got: $maps|$plan)"
fi

# ---- a genuinely multi-extent clone (fragmented/sparse) IS recognized as
# already-shared, so a re-run leaves it alone instead of re-cloning it and
# re-counting its size as reclaimed. A check that trusted only a single
# whole-file extent would re-clone every large (multi-extent) file -- and any
# sparse file -- on every run and re-count it. F_PUNCHHOLE forces a
# deterministic multi-extent layout (data | hole | data); `cp -c` clones it,
# and clonefile reproduces the whole map, hole included, so the clone's map
# equals the canonical's and the engine must report it as already-saved,
# reclaiming nothing.
d="$WORK/multiextent"
mkdir "$d"
head -c 16777216 /dev/zero | tr '\0' '\253' >"$d/canon"
# Block-aligned, leaving data | 8 MiB hole | data.
"$INJECT/fs_probe" punch "$d/canon" 4194304 8388608
sync
cp -c "$d/canon" "$d/dup" # clonefile: dup shares canon's full map, hole included
# Premise: canon really is multi-extent and the clone's map matches it -- a
# single-extent file would pass a single-extent check too and prove nothing.
maps="$("$INJECT/fileops" extents "$d/canon")|$("$INJECT/fileops" shares "$d/canon" "$d/dup")"
case $maps in
    "ok "[2-9]"|ok shares" | "ok "[1-9][0-9]*"|ok shares") pass "multi-extent: premise (canon is multi-extent; clone's map matches)" ;;
    *) fail "multi-extent: premise (canon is multi-extent; clone's map matches) (got: $maps)" ;;
esac
ino_before=$(ino "$d/dup")
out=$(report "$d/canon" "$d/dup" | "$ENGINE" apply --apply --work-dir "$WORK/.work" 2>/dev/null)
assert_eq "multi-extent: re-run leaves the multi-extent clone untouched (inode stable)" "$(ino "$d/dup")" "$ino_before"
case "$out" in
    *"already saved by earlier clones: "*" across 1 files"*) pass "multi-extent: a fragmented/sparse clone is recognized as already-shared" ;;
    *) fail "multi-extent: fragmented/sparse clone NOT recognized -- would be re-cloned and re-counted (got: $out)" ;;
esac
case "$out" in
    *"reclaimed: 0.0 B allocated (0.0 B logical) across 0 files"*) pass "multi-extent: re-run reclaims nothing new (no double-count)" ;;
    *) fail "multi-extent: re-run re-counted the clone as reclaimed (got: $out)" ;;
esac

# ---- cloud-backed roots are excluded from the scan by default, so a
# broad run never reads -- and re-downloads -- evicted iCloud Drive / File
# Provider / Photos content; --include-cloud opts back in. The download would
# happen at fclones read-time, so the protection must be a scan exclude (not just
# an apply-time skip). Stub fclones to record its argv and assert the defaults
# are present, and dropped under --include-cloud. ----
d="$WORK/cloud"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
if grep -qxF '**/Library/Mobile Documents/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/CloudStorage/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/*.photoslibrary/**' "$d/argv" 2>/dev/null; then
    pass "dataless: cloud roots (iCloud Drive, CloudStorage, Photos) are excluded from the scan by default"
else
    fail "dataless: default cloud excludes missing (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --include-cloud >/dev/null 2>&1 || true
if grep -qxF '**/Library/Mobile Documents/**' "$d/argv" 2>/dev/null; then
    fail "dataless: --include-cloud should drop the default cloud excludes but did not"
else
    pass "dataless: --include-cloud opts back into scanning the cloud roots"
fi

# ---- a dataless (cloud-evicted) file is detected from the SF_DATALESS
# st_flags bit alone: test_apply.sh holds this case ("dataless: ..."), with
# the flag set by a library, since only a signed-in cloud account makes a real
# one; test_apply_trees.sh clones a file with another flag (hidden) set. ----

# ---- the --git preset lowers --min to 1 -- every non-empty file frees
# a whole 4 KiB block when deduped, so there is no useful floor for git-/CI-heavy
# trees -- and an explicit --min still overrides it, in either order.
# Stub fclones to report the --min value it actually received. ----
d="$WORK/gitpreset"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
prev=""; for a in "\$@"; do [ "\$prev" = "--min" ] && printf 'min=%s\n' "\$a"; prev="\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --git >/dev/null 2>&1 || true
assert_eq "min: --git preset lowers --min to 1" "$(cat "$d/argv")" "min=1"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --git --min 4096 >/dev/null 2>&1 || true
assert_eq "min: explicit --min after --git wins" "$(cat "$d/argv")" "min=4096"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --min 4096 --git >/dev/null 2>&1 || true
assert_eq "min: explicit --min before --git wins (order-independent)" "$(cat "$d/argv")" "min=4096"

# ---- after --apply, the tool warns that local Time Machine snapshots
# may still hold the reclaimed space (a common source of confusion) -- a note
# only, on stderr, never deleting snapshots; and no note when none are present.
# Stub fclones (empty report) and tmutil to control whether snapshots "exist". ----
d="$WORK/snapnote"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
cat >"$d/bin/tmutil" <<'EOF'
#!/bin/sh
echo "com.apple.TimeMachine.2026-05-25-020000.local"
EOF
chmod +x "$d/bin/tmutil"
note=$(PATH="$d/bin:$PATH" "$SCRIPT" --apply --scope "$d/scope" 2>&1 >/dev/null)
case "$note" in
    *thinlocalsnapshots*) pass "snapshots: --apply warns that local snapshots may hold the reclaimed space" ;;
    *) fail "snapshots: apply did not surface the snapshot note (got: $note)" ;;
esac
cat >"$d/bin/tmutil" <<'EOF'
#!/bin/sh
EOF
note2=$(PATH="$d/bin:$PATH" "$SCRIPT" --apply --scope "$d/scope" 2>&1 >/dev/null)
case "$note2" in
    *thinlocalsnapshots*) fail "snapshots: emitted the note when no local snapshots exist (got: $note2)" ;;
    *) pass "snapshots: no note when there are no local snapshots" ;;
esac

# ---- a run that overlaps another does nothing and says so ----
# fclones locks its hash database on open, so the second of two runs sharing it
# would fail outright, and two runs over one scope would share its work
# directory. The cached fclones starts holding a lock on the cache directory, and a run
# that finds it held stops, changing nothing. The first run here is a real
# wrapper run whose stub fclones parks mid-hash until released; the wrapper is
# then killed, so the lock under test is the one fclones holds. Its temp files
# go to the scratch tree, since the kill skips its cleanup.
d="$WORK/cachelock"
mkdir -p "$d/bin" "$d/scope" "$d/home" "$d/tmp"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
if mv "$d/park" "$d/parked" 2>/dev/null; then
    printf '%s\n' "\$@" >"$d/argv.first"
    printf '%s\n' "\$\$" >"$d/started.tmp"
    mv "$d/started.tmp" "$d/started"
    # Parked until released, or until the scratch tree is gone with the suite;
    # the bound is only a backstop for a broken fixture.
    i=0
    while [ ! -f "$d/release" ] && [ -d "$d" ] && [ "\$i" -lt 3000 ]; do
        sleep 0.1
        i=\$((i + 1))
    done
else
    printf '%s\n' "\$@" >"$d/argv"
fi
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
: >"$d/park"
TMPDIR="$d/tmp" HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 &
first=$!
# Bounded wait for the first run to be hashing; it normally takes well under a second.
i=0
while [ ! -f "$d/started" ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
done
if [ -f "$d/started" ]; then
    # The lock is fclones' own, not the wrapper's: with the first wrapper gone
    # and its fclones still hashing, the cache is still taken.
    kill -KILL "$first" 2>/dev/null || true
    wait "$first" 2>/dev/null || true
    if kill -0 "$(cat "$d/started")" 2>/dev/null; then
        pass "cache lock: the first run's fclones outlives its wrapper"
    else
        fail "cache lock: the first run's fclones did not outlive its wrapper"
    fi
    rm -f "$d/argv"
    rc=0
    err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
    assert_eq "cache lock: a run overlapping another exits cleanly" "$rc" 0
    case "$err" in
        *"another apfs-dedupe run is in progress"*"this run did nothing"*) pass "cache lock: the overlapping run says another run is in progress" ;;
        *) fail "cache lock: the overlapping run did not say so (got: $err)" ;;
    esac
    if [ -f "$d/argv" ]; then
        fail "cache lock: the overlapping run went on to scan"
    else
        pass "cache lock: the overlapping run does not scan"
    fi
else
    fail "cache lock: the first run never reached fclones"
fi
: >"$d/release"
if grep -qx -- '--cache' "$d/argv.first"; then pass "cache lock: the run holding the lock uses the cache"; else fail "cache lock: the run holding the lock did not use the cache"; fi
# A lock that cannot be taken at all (here the cache directory cannot be made)
# also leaves the scan uncached rather than failing it.
mkdir -p "$d/locked-home"
chmod 555 "$d/locked-home"
rm -f "$d/argv"
rc=0
err=$(HOME="$d/locked-home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
chmod 755 "$d/locked-home"
assert_eq "cache lock: a run that cannot take the lock succeeds" "$rc" 0
case "$err" in
    *"cannot lock the hash cache"*"$d/locked-home"*) pass "cache lock: a run that cannot take the lock says why" ;;
    *) fail "cache lock: a run that cannot take the lock did not say why (got: $err)" ;;
esac
if [ ! -f "$d/argv" ]; then
    fail "cache lock: a run that cannot take the lock never ran fclones"
elif grep -qx -- '--cache' "$d/argv"; then
    fail "cache lock: a run that cannot take the lock still used the cache"
else
    pass "cache lock: a run that cannot take the lock hashes without the cache"
fi
case "$err" in
    *"could not be read"*) fail "cache lock: the lock failure was counted as an unreadable folder (got: $err)" ;;
    *) pass "cache lock: the lock failure is not counted as an unreadable folder" ;;
esac

# hold_flock PATH CTL: another process holds an exclusive flock on PATH, as a
# run holds the cache directory and fclones by hand holds its db, until
# release_flock CTL. CTL names files outside the cache, so the holder adds
# nothing to it.
hold_flock() {
    mkfifo "$2.in" "$2.out"
    "$INJECT/lock" "$1" <"$2.in" >"$2.out" &
    HOLDER=$!
    exec 7>"$2.in"
    read -r _ <"$2.out"
}
entries() { # entries DIR  ->  the names in DIR, sorted, on one line
    find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' '
}
release_flock() {
    exec 7>&-
    wait "$HOLDER" 2>/dev/null || true
    rm -f "$1.in" "$1.out"
}

# ---- a hash cache past its size is cleared, by name and in order ----
# fclones never prunes its cache, so past 4 GiB a run removes fclones' own cache
# files and says so. Only those count, and only those go: clones of one file
# under its snapshot name make the cache read past the bound while holding one
# file's blocks, and the empty blobs directory, a work directory an interrupted
# apply left there and a file of the user's are all left as they are.
d="$WORK/cache-size"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
fc="$d/home/Library/Caches/fclones"
mkdir -p "$fc/blobs" "$fc/.apfsdedupe-work-1" "$d/seed"
printf 'original\n' >"$fc/.apfsdedupe-work-1/original"
printf 'mine\n' >"$fc/mine"
printf 'outside\n' >"$d/outside"
head -c 67108864 /dev/zero | tr '\0' 'x' >"$d/seed/snap"
fill_cache() {
    printf 'conf\n' >"$fc/conf"
    printf 'db\n' >"$fc/db"
    i=1
    while [ "$i" -le 65 ]; do
        cp -c "$d/seed/snap" "$fc/snap.$(printf '%016X' "$i")"
        i=$((i + 1))
    done
}
cache_files() { # fclones' own plain files left in the cache
    find "$fc" -maxdepth 1 -type f \( -name conf -o -name db -o -name 'snap.*' \) | wc -l | tr -d ' '
}
fill_cache
rc=0
err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*"the hash cache ($fc) held"*"past 4 GiB, so it was cleared; this run hashes from scratch"*) pass "cache size: a cache past 4 GiB is cleared, and the run says so" ;;
    *) fail "cache size: a cache past 4 GiB was not cleared (rc=$rc, got: $err)" ;;
esac
assert_eq "cache size: fclones' own files are gone" "$(cache_files)" "0"
if [ "$(entries "$fc")" = ".apfsdedupe-work-1 blobs mine " ] && [ -f "$fc/.apfsdedupe-work-1/original" ]; then
    pass "cache size: clearing leaves what is not fclones' own plain files"
else
    fail "cache size: clearing removed something else ($(entries "$fc"))"
fi
# A file that cannot be removed stops the clearing there, before every file
# after it: with the first snapshot stuck, the other snapshots, db and conf are
# all still there for fclones to open. The note reaches the wrapper in its own
# file, not in fclones' stderr, so its "Operation not permitted" is not counted
# as a folder it could not read.
fill_cache
chflags uchg "$fc/snap.0000000000000001"
rc=0
err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
chflags nouchg "$fc/snap.0000000000000001"
case "$rc:$err" in
    0:*"could not be cleared (snap.0000000000000001: Operation not permitted)"*"this run uses it as it is"*) pass "cache size: a file that cannot be removed is reported" ;;
    *) fail "cache size: a file that cannot be removed was not reported (rc=$rc, got: $err)" ;;
esac
case "$err" in
    *"could not be read"*) fail "cache size: the clearing failure was counted as an unreadable folder (got: $err)" ;;
    *) pass "cache size: the clearing failure is not counted as an unreadable folder" ;;
esac
assert_eq "cache size: clearing stops at the file it cannot remove, before every file after it" "$(cache_files)" "67"
# fclones --cache run by hand holds a flock on db, not the run's lock on the
# directory; a cache it has open is left whole.
fill_cache
hold_flock "$fc/db" "$d/db-lock"
rc=0
err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
release_flock "$d/db-lock"
case "$rc:$err" in
    0:*"could not be cleared (a run is using it)"*) pass "cache size: a cache fclones has open by hand is reported in use" ;;
    *) fail "cache size: a cache fclones has open by hand was not reported (rc=$rc, got: $err)" ;;
esac
assert_eq "cache size: a cache fclones has open by hand is left whole" "$(cache_files)" "67"
# fclones reads any snap. entry as a snapshot and follows a link at db, and
# either one left behind without db would break the cache: a link in either
# place, or a snap. name not in sled's own form, leaves the cache whole, and
# the link's target untouched.
for odd in link-snapshot link-db link-conf other-snapshot db-in-capitals conf-in-capitals; do
    fill_cache
    name=""
    case "$odd" in
        link-snapshot)
            ln -s "$d/outside" "$fc/snap.00000000000000FF"
            want="snap.00000000000000FF is not a plain file"
            ;;
        link-db | link-conf)
            name=${odd#link-}
            rm "$fc/$name"
            ln -s "$d/outside" "$fc/$name"
            want="$name is not a plain file"
            ;;
        other-snapshot)
            printf 'old\n' >"$fc/snap.old"
            want="snap.old is not one of fclones' own snapshot files"
            ;;
        db-in-capitals | conf-in-capitals)
            # On a volume that ignores case, as the suite's usually is, DB or
            # CONF is the file fclones opens; the clear does not fold case, so
            # it stops.
            name=${odd%-in-capitals}
            case "$name" in
                db) upper=DB ;;
                *) upper=CONF ;;
            esac
            mv "$fc/$name" "$fc/$upper"
            want="$name is not listed under that exact name"
            if [ ! -e "$fc/$name" ]; then
                mv "$fc/$upper" "$fc/$name"
                pass "cache size: $odd needs a volume that ignores case (skipped)"
                continue
            fi
            ;;
    esac
    rc=0
    err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
    case "$odd" in
        link-snapshot) [ -L "$fc/snap.00000000000000FF" ] && kept=yes || kept=no ;;
        link-*) [ -L "$fc/$name" ] && kept=yes || kept=no ;;
        other-snapshot) [ -f "$fc/snap.old" ] && kept=yes || kept=no ;;
        *-in-capitals) [ "$(entries "$fc" | tr ' ' '\n' | grep -cx "$upper")" = 1 ] && kept=yes || kept=no ;;
    esac
    assert_eq "cache size: $odd itself is kept" "$kept" "yes"
    rm -f "$fc/snap.00000000000000FF" "$fc/snap.old"
    case "$odd" in
        *-in-capitals) mv "$fc/$upper" "$fc/$name" ;;
    esac
    left=$(cache_files)
    if [ -n "$name" ] && [ -L "$fc/$name" ]; then
        rm "$fc/$name"
        left=$((left + 1))
    fi
    case "$rc:$err" in
        0:*"could not be cleared ($want)"*) pass "cache size: $odd leaves the cache, saying why" ;;
        *) fail "cache size: $odd was not reported (rc=$rc, got: $err)" ;;
    esac
    assert_eq "cache size: $odd leaves fclones' files in place" "$left" "67"
    assert_eq "cache size: $odd leaves the link's target alone" "$(cat "$d/outside")" "outside"
done
# With a note file that cannot be written, what became of the cache still
# reaches stderr, which the wrapper replays: the whole note, as one line, and
# the cache it describes is gone.
fill_cache
rc=0
err=$(HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" --note "$d/no-such-dir/note" -- true 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*"the hash cache ($fc) held"*"so it was cleared"*) pass "cache size: the note reaches stderr when its file cannot be written" ;;
    *) fail "cache size: the note was lost when its file could not be written (rc=$rc, got: $err)" ;;
esac
assert_eq "cache size: the note on stderr is the whole note" "$err" \
    "note: the hash cache ($fc) held 4.1 GiB, past 4 GiB, so it was cleared; this run hashes from scratch."
assert_eq "cache size: the cache the note on stderr describes is cleared" "$(cache_files)" "0"
# The descriptors the command inherits: 0, 1 and 2, the locked cache
# directory, whose lock it then holds, and after a clear that removed db the
# removed db, whose lock keeps an fclones that opened it just before from
# writing a snapshot for a database that is gone. A clear that stopped before
# removing db leaves no descriptor to it, so fclones can lock the db it opens.
# The engine starts with only 0-2 (test/helpers/stdfds.c), so a descriptor
# the suite was given is not counted as one the command inherits from it.
inherited() { # inherited: with-cache-lock's command lists its descriptors
    HOME="$d/home" "$INJECT/stdfds" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" --note "$d/note" -- \
        sh -c '/usr/sbin/lsof -a -p $$ -d 0-1023 -F fn; :' </dev/null 2>/dev/null \
        | awk '/^f/ { fd = substr($0, 2) } /^n/ { printf "%s ", (fd < 3 ? fd : substr($0, 2)) }'
}
fill_cache
assert_eq "cache lock: after a clear the command inherits 0-2, the cache directory and the removed db" \
    "$(inherited)" "0 1 2 $fc $fc/db "
fill_cache
chflags uchg "$fc/snap.0000000000000001"
held=$(inherited)
chflags nouchg "$fc/snap.0000000000000001"
assert_eq "cache lock: after a clear that stopped before db the command inherits 0-2 and the cache directory" \
    "$held" "0 1 2 $fc "
# The moments and failures below come from test/inject/files.c, with its
# state in $d/state (see that file's header).
cs="$d/state"
mkdir -p "$cs"
cache_engine() { # cache_engine ARGS...: the engine with files.c, output in $out, status in $rc
    rc=0
    out=$(HOME="$d/home" DYLD_INSERT_LIBRARIES="$INJECT/files.dylib" INJECT_STATE="$cs" \
        "$TREE/lib/apfs-dedupe-engine" "$@" 2>&1) || rc=$?
}
# An fclones that starts between the clear's lock on db and its listing
# makes a new db; the clear must see that db is not the one it locked, and
# remove nothing, or it would pull the database from under that fclones.
fill_cache
printf 'readdir\n' >"$cs/hook-on"
cat >"$cs/hook" <<EOF
[ "\$1:\$3" = "before:1" ] || exit 0
printf 'new db\\n' >"$fc/db.new" && mv "$fc/db.new" "$fc/db"
EOF
cache_engine clear-cache
rm "$cs/hook-on" "$cs/hook"
assert_eq "cache lock: a db replaced before the clear lists the cache leaves it all, as in use" \
    "$rc|$out|$(cache_files)|$(cat "$fc/db")" \
    "1|The fclones hash cache at $fc was left in place (a run is using it); run the uninstall again once it has finished to remove it.|67|new db"
# A cache that cannot be listed cannot be measured; the run says so and goes
# on with the cache as it is, since only the size check failed.
printf '5\n' >"$cs/readdir-errno"
rm -f "$d/note"
cache_engine with-cache-lock --why "$d/why" --note "$d/note" -- sh -c 'echo ran'
rm "$cs/readdir-errno"
assert_eq "cache lock: a listing that fails leaves the cannot-measure note and runs the command" \
    "$rc|$out|$(cat "$d/note")|$(cache_files)" \
    "0|ran|note: cannot measure the hash cache ($fc: Input/output error).|67"
# A lock that fails for any reason but another holder is not contention:
# with-cache-lock sends the run uncached with the reason, and clear-cache
# leaves the cache, saying why.
printf '77\n' >"$cs/flock-errno"
rm -f "$d/why"
cache_engine with-cache-lock --why "$d/why" -- sh -c 'echo ran'
assert_eq "cache lock: a lock that fails, not held elsewhere, runs nothing and gives the reason" \
    "$rc|$out|$(cat "$d/why")" "73||$fc: No locks available"
cache_engine clear-cache
rm "$cs/flock-errno"
assert_eq "cache lock: clear-cache leaves the cache when its lock fails, not held elsewhere" \
    "$rc|$out|$(cache_files)" \
    "1|The fclones hash cache at $fc was left in place (No locks available).|67"
# with-cache-lock becomes the command it runs, so the caller gets that
# command's own status, whether it exits or is killed: the wrapper reads any
# status but the lock's two as fclones'.
rc=0
HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- sh -c 'exit 3' || rc=$?
assert_eq "cache lock: the command's exit status is the caller's" "$rc" "3"
rc=0
HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- sh -c 'kill -TERM $$' || rc=$?
assert_eq "cache lock: the signal that ends the command is the caller's" "$rc" "143"
# A scanner that cannot be started is a failure the wrapper replays in full
# and passes on, the same as fclones failing: the engine says so in one line
# naming itself, with the status a shell gives a command it cannot run.
printf '#!%s/no-such-interpreter\n' "$d" >"$d/unrunnable"
chmod +x "$d/unrunnable"
rc=0
err=$(HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- "$d/unrunnable" 2>&1) || rc=$?
assert_eq "cache lock: a command that cannot be run is named on one line" "$rc:$err" \
    "127:apfs-dedupe-engine: cannot run $d/unrunnable: No such file or directory"
mkdir -p "$d/unrunnable-scope"
rc=0
err=$(HOME="$d/home" APFS_DEDUPE_FCLONES="$d/unrunnable" "$SCRIPT" --scope "$d/unrunnable-scope" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    "127:"*"apfs-dedupe-engine: cannot run $d/unrunnable: No such file or directory"*"error: fclones exited with status 127")
        pass "cache lock: the wrapper replays the engine's line and passes the status on"
        ;;
    *) fail "cache lock: the wrapper did not replay the engine's line (rc=$rc, got: $err)" ;;
esac
rc=0
# PATH is left as it is: the sanitizer build looks on it for a symbolizer.
err=$(HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- apfs-dedupe-no-such-command 2>&1) || rc=$?
assert_eq "cache lock: a command not found on PATH is named on one line" "$rc:$err" \
    "127:apfs-dedupe-engine: cannot run apfs-dedupe-no-such-command: No such file or directory"
# An empty command names no program, and is named on one line as well.
rc=0
err=$(HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- "" 2>&1) || rc=$?
assert_eq "cache lock: an empty command is named on one line" "$rc:$err" \
    "127:apfs-dedupe-engine: cannot run : No such file or directory"
cache_usage="usage: apfs-dedupe-engine with-cache-lock --why FILE [--note FILE] -- COMMAND ARG...
       apfs-dedupe-engine clear-cache"
for args in "with-cache-lock" "with-cache-lock --why $d/why" "with-cache-lock --why $d/why --" \
    "with-cache-lock --why $d/why --note $d/note true" "with-cache-lock --note $d/note --why $d/why -- true" \
    "clear-cache extra"; do
    rc=0
    # shellcheck disable=SC2086  # each case is a list of words
    err=$(HOME="$d/home" "$TREE/lib/apfs-dedupe-engine" $args 2>&1) || rc=$?
    assert_eq "cache lock: $args is a usage error" "$rc:$err" "64:$cache_usage"
done
# A cache directory that cannot be made is reported with the reason the
# component that is wrong gives; the reason goes in the --why file and the
# scan goes on without the cache.
mkdir -p "$d/mk/readonly" "$d/mk/cache-is-file/Library/Caches" "$d/mk/rel"
chmod 555 "$d/mk/readonly"
: >"$d/mk/home-is-file"
: >"$d/mk/cache-is-file/Library/Caches/fclones"
for case in "readonly:Permission denied" "home-is-file:Not a directory" "cache-is-file:File exists"; do
    home="$d/mk/${case%%:*}"
    rm -f "$d/why"
    rc=0
    HOME="$home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- true || rc=$?
    assert_eq "cache lock: a cache under ${case%%:*} cannot be made" "$rc:$(cat "$d/why")" \
        "73:$home/Library/Caches/fclones: ${case#*:}"
done
chmod 755 "$d/mk/readonly"
rc=0
(cd "$d/mk" && HOME=rel "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- true) || rc=$?
assert_eq "cache lock: a relative HOME is made relative to the working directory" \
    "$rc:$(test -d "$d/mk/rel/Library/Caches/fclones" && echo made)" "0:made"
rc=0
HOME="$d/mk/slashes//" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- true || rc=$?
assert_eq "cache lock: a HOME ending in slashes is made" \
    "$rc:$(test -d "$d/mk/slashes/Library/Caches/fclones" && echo made)" "0:made"
# A cache path holding a newline or a backslash is written escaped, as a
# plan line writes a path: the wrapper reads only the first line of the --why
# file, so a raw newline there would hide the reason, and in a log it would
# forge a line. Ordinary paths are written as they are.
nl_home="$d/mk/new
line"
: >"$nl_home"
rc=0
HOME="$nl_home" "$TREE/lib/apfs-dedupe-engine" with-cache-lock --why "$d/why" -- true || rc=$?
assert_eq "cache lock: a newline in the cache path is escaped in the reason" "$rc:$(cat "$d/why")" \
    "73:$d/mk/new\\nline/Library/Caches/fclones: Not a directory"
bs_home="$d/mk/back\\slash"
mkdir -p "$bs_home/Library/Caches/fclones"
: >"$bs_home/Library/Caches/fclones/conf"
rc=0
out=$(HOME="$bs_home" "$TREE/lib/apfs-dedupe-engine" clear-cache) || rc=$?
assert_eq "cache lock: a backslash in the cache path is escaped when the cache is cleared" "$rc:$out" \
    "0:Removed the fclones hash cache files at $d/mk/back\\\\slash/Library/Caches/fclones."
# Under the bound, and with only other files large, nothing is said.
rm -f "$fc"/snap.*
big="$d/other-big"
mkdir -p "$big"
head -c 67108864 /dev/zero | tr '\0' 'x' >"$big/seed"
i=0
while [ "$i" -lt 65 ]; do
    # Look-alikes of the snapshot name that sled never writes, and other files.
    cp -c "$big/seed" "$fc/snap.backup$i"
    i=$((i + 1))
done
rc=0
err=$(HOME="$d/home" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*"past 4 GiB"*) fail "cache size: files fclones does not keep were counted (got: $err)" ;;
    0:*) pass "cache size: only fclones' own cache files are counted" ;;
    *) fail "cache size: the run under the bound failed (rc=$rc, got: $err)" ;;
esac

# ---- the per-user agent caps its own log so a daily scheduled run cannot grow it
# without bound. When APFS_DEDUPE_LOGFILE names a file over the size cap, the run
# gzips a copy aside and truncates the original in place (copytruncate -- the agent
# can't register a newsyslog rule without the root its install refuses). The
# consequence under test is the feature itself: an oversized log is bounded, its
# history kept compressed, and the archives stay capped rather than relocating the
# growth. Stub fclones (empty report) so the run is a fast no-op around the
# rotation, which happens at startup before fclones is called. Size-gated, so the
# test is deterministic with no clock dependence. ----
d="$WORK/logrotate"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
log="$d/agent.log"
marker="ROTATED_CONTENT_MARKER"
# A log over the 1 MiB cap, led by a marker we must find again in the archive.
{
    printf '%s\n' "$marker"
    head -c 1100000 /dev/zero | tr '\0' 'x'
} >"$log"
APFS_DEDUPE_LOGFILE="$log" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
# The live log is truncated (the run wrote nothing to it -- launchd does that in
# production -- so it is now empty) and its prior content lives in the gz archive.
if [ -f "$log.1.gz" ] && ! grep -qF "$marker" "$log" 2>/dev/null \
    && gunzip -c "$log.1.gz" 2>/dev/null | grep -qF "$marker"; then
    pass "logrotate: oversized agent log truncated in place, prior content preserved gzipped"
else
    fail "logrotate: oversized log not rotated into the archive (live size $(stat -f %z "$log" 2>/dev/null))"
fi
# A log under the cap is left untouched -- no spurious rotation or churn.
small="$d/small.log"
printf 'under the cap\n' >"$small"
APFS_DEDUPE_LOGFILE="$small" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
if [ ! -f "$small.1.gz" ] && [ "$(cat "$small")" = "under the cap" ]; then
    pass "logrotate: a log under the cap is left untouched"
else
    fail "logrotate: rotated a log that was under the cap"
fi
# Archives stay bounded too (keep=3): rotating several times must leave exactly
# three .gz generations, not an ever-growing pile -- otherwise rotation would just
# relocate the unbounded growth into archive files. Each cycle refills the live log
# over the cap, then runs. With the one rotation above, that is five rotations.
i=0
while [ "$i" -lt 4 ]; do
    head -c 1100000 /dev/zero | tr '\0' 'x' >"$log"
    APFS_DEDUPE_LOGFILE="$log" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
    i=$((i + 1))
done
gz_count=$(find "$d" -maxdepth 1 -name 'agent.log.*.gz' | wc -l | tr -d ' ')
assert_eq "logrotate: archives bounded at the keep count after repeated rotation" "$gz_count" "3"

# A rotation it cannot finish must not abort the sweep -- rotate_log is best-effort
# (docs/architecture.md). Make the oversized log read-only: rotate_log writes the gz
# archive, then its in-place truncate is denied. Under set -eu an unguarded
# redirection would exit non-zero right there, before fclones ever runs; the guard
# keeps the sweep going. Assert the run still finishes cleanly (the no-op sweep's 0).
ro="$d/readonly.log"
head -c 1100000 /dev/zero | tr '\0' 'x' >"$ro"
chmod 0444 "$ro"
if APFS_DEDUPE_LOGFILE="$ro" PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1; then
    ro_rc=0
else
    ro_rc=$?
fi
chmod 0644 "$ro" # restore so the $WORK cleanup can remove it
assert_eq "logrotate: a truncate it cannot perform does not abort the sweep" "$ro_rc" "0"

# ---- app-private Library data (Mail/Messages/Safari/Containers) is
# excluded from the scan by default -- it is TCC-protected (so scanning prompts
# for or is denied access) and a poor dedup target -- and --include-app-data opts
# back in. Same flag-gated argv construction as the cloud excludes, an
# independent branch with a real consequence (privacy + prompt noise), so stub
# fclones to record its argv and assert the defaults are present, then dropped
# under the flag. ----
d="$WORK/appdata"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
if grep -qxF '**/Library/Mail/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/Messages/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/Safari/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/Containers/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/Group Containers/**' "$d/argv" 2>/dev/null; then
    pass "app-data: Mail/Messages/Safari/Containers excluded from the scan by default"
else
    fail "app-data: default app-private excludes missing (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --include-app-data >/dev/null 2>&1 || true
if grep -qxF '**/Library/Mail/**' "$d/argv" 2>/dev/null; then
    fail "app-data: --include-app-data should drop the default app-private excludes but did not"
else
    pass "app-data: --include-app-data opts back into scanning app-private Library data"
fi

# ---- OS-managed ~/Library data and the Trash are excluded from the scan too --
# The machine-generated, churning, TCC-protected stores beside the app-private
# ones (Spotlight index, on-device intelligence, daemon containers) and the Trash
# (files pending deletion) are never useful dedup targets. --include-app-data
# re-includes the ~/Library set; the Trash exclude is unconditional. Stub fclones
# to record argv and assert both. ----
d="$WORK/osdata"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" >/dev/null 2>&1 || true
if grep -qxF '**/Library/Metadata/CoreSpotlight/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/Library/Daemon Containers/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/.Trash/**' "$d/argv" 2>/dev/null \
    && grep -qxF '**/.Trashes/**' "$d/argv" 2>/dev/null; then
    pass "system-data: OS-managed Library trees and the Trash excluded by default"
else
    fail "system-data: default system/Trash excludes missing (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d/scope" --include-app-data >/dev/null 2>&1 || true
if grep -qxF '**/Library/Metadata/CoreSpotlight/**' "$d/argv" 2>/dev/null; then
    fail "system-data: --include-app-data should drop the OS-managed excludes but did not"
elif grep -qxF '**/.Trash/**' "$d/argv" 2>/dev/null; then
    pass "system-data: --include-app-data re-includes Library data but the Trash stays excluded"
else
    fail "system-data: Trash exclude should be unconditional but was dropped"
fi

# ---- --require-ac defers the scheduled sweep when not on AC power ----
# The install-daily.sh jobs pass --require-ac so a best-effort sweep on battery --
# e.g. a laptop during a power outage -- skips and waits for the next run on AC
# rather than spinning the disk and draining the battery. Stub pmset to report
# battery and fclones to record whether it ran: the wrapper must exit 0 (deferred,
# not failed) WITHOUT scanning, since the gate sits before the scan. (Stubbing pmset
# on PATH mirrors the tmutil/fclones stubs above.)
d="$WORK/requireac-batt"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/pmset" <<'EOF'
#!/bin/sh
echo "Now drawing from 'Battery Power'"
EOF
chmod +x "$d/bin/pmset"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
: > "$d/fclones-ran"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
rc=0
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --require-ac --apply --scope "$d/scope" --min 1 2>&1) || rc=$?
assert_eq "require-ac: a battery run exits 0 (deferred, not failed)" "$rc" "0"
if [ ! -e "$d/fclones-ran" ]; then
    pass "require-ac: on battery the sweep defers before scanning (fclones never ran)"
else
    fail "require-ac: on battery the sweep scanned anyway"
fi
case "$out" in
    *battery*) pass "require-ac: the battery deferral is logged" ;;
    *) fail "require-ac: battery deferral not logged (got: $out)" ;;
esac

# ---- --require-ac runs normally when on AC power ----
# The gate must defer ONLY on battery; on AC (and on a desktop, which always reads
# as AC) the sweep runs as usual. Stub pmset to report AC, leave real fclones on
# PATH, and confirm a real duplicate is still cloned -- proof the gate lets an AC
# run through end to end.
d="$WORK/requireac-ac"
mkdir -p "$d/bin" "$d/scope"
cat >"$d/bin/pmset" <<'EOF'
#!/bin/sh
echo "Now drawing from 'AC Power'"
EOF
chmod +x "$d/bin/pmset"
head -c 4096 /dev/urandom >"$d/scope/canon"
cp "$d/scope/canon" "$d/scope/dup"
a_before=$(ino "$d/scope/canon")
b_before=$(ino "$d/scope/dup")
PATH="$d/bin:$PATH" "$SCRIPT" --require-ac --apply --scope "$d/scope" --min 1 >/dev/null 2>&1
if cmp -s "$d/scope/canon" "$d/scope/dup" \
    && { [ "$(ino "$d/scope/canon")" != "$a_before" ] || [ "$(ino "$d/scope/dup")" != "$b_before" ]; }; then
    pass "require-ac: on AC the sweep runs and clones a duplicate"
else
    fail "require-ac: on AC the gate wrongly blocked the sweep"
fi

# ---- the prefilter: proven clones are not re-hashed, and nothing else changes ----
# Without the prefilter a re-run over a deduped tree hashes every clone again.
# The wrapper lists the scope first (src/prefilter.c) and offers fclones only
# one file of each set that shares one data stream; the rest are added back to
# the report.
# The recording stub below passes everything to the real fclones and keeps what
# it was given on stdin, which is what proves a file was not hashed.
REAL_FCLONES=$(command -v fclones)
d="$WORK/prefilter"
mkdir -p "$d/bin" "$d/scope/x"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
case " \$* " in
    *" --stdin "*) tee "$d/stdin" | "$REAL_FCLONES" "\$@" ;;
    *) : > "$d/stdin"; "$REAL_FCLONES" "\$@" ;;
esac
EOF
chmod +x "$d/bin/fclones"
s="$d/scope"
head -c 65536 /dev/urandom >"$s/a"
cp -c "$s/a" "$s/b"
cp -c "$s/a" "$s/x/c"
cp "$s/a" "$s/plain"
ia=$(ino "$s/a")
ib=$(ino "$s/b")
ic=$(ino "$s/x/c")
ip=$(ino "$s/plain")
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$s" --min 1 2>/dev/null)
offered=$(grep -cxE "$s/(a|b|x/c)" "$d/stdin" || true)
assert_eq "prefilter: one file of a clone set is offered to fclones" "$offered" "1"
if grep -qxF "$s/plain" "$d/stdin"; then pass "prefilter: a plain copy is still hashed"; else fail "prefilter: a plain copy was not offered"; fi
case "$out" in
    *"would clone "*" -> $s/plain "*) pass "prefilter: the plain copy is planned against the set" ;;
    *) fail "prefilter: plain copy not planned (got: $out)" ;;
esac
case "$out" in
    *"already saved by earlier clones: "*" across 2 files"*) pass "prefilter: the withheld clones are reported as already saved" ;;
    *) fail "prefilter: withheld clones not reported as saved (got: $out)" ;;
esac
case "$out" in
    *"not re-hashed: 2 files"*) pass "prefilter: the summary says how many files were not re-hashed" ;;
    *) fail "prefilter: no not-re-hashed line (got: $out)" ;;
esac
plain_out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$s" --min 1 --no-prefilter 2>/dev/null)
if grep -qxF -- '--stdin' "$d/argv"; then fail "prefilter: --no-prefilter still fed fclones a list"; else pass "prefilter: --no-prefilter walks with fclones as before"; fi
assert_eq "prefilter: the plan is the same without it" \
    "$(printf '%s\n' "$out" | grep -E '^(would clone|already saved|would reclaim)' | sed 's/ -> .*//; s/^would clone .*/would clone/' | sort)" \
    "$(printf '%s\n' "$plain_out" | grep -E '^(would clone|already saved|would reclaim)' | sed 's/ -> .*//; s/^would clone .*/would clone/' | sort)"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$s" --min 1 --apply >/dev/null 2>&1
if [ "$(ino "$s/plain")" != "$ip" ] && cmp -s "$s/a" "$s/plain"; then pass "prefilter: --apply clones the plain copy"; else fail "prefilter: --apply did not clone the plain copy"; fi
assert_eq "prefilter: --apply leaves the existing clones alone" "$(ino "$s/a") $(ino "$s/b") $(ino "$s/x/c")" "$ia $ib $ic"

# With nothing to hold back the scan is the plain fclones walk.
d5="$WORK/prefilter-none"
mkdir -p "$d5"
head -c 4096 /dev/urandom >"$d5/a"
cp "$d5/a" "$d5/b"
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d5" --min 1 >/dev/null 2>&1
if grep -qxF -- '--stdin' "$d/argv"; then fail "prefilter: a scope with no clones was not the plain walk"; else pass "prefilter: a scope with no clones is the plain fclones walk"; fi

# A clone that has since been written, even with the same bytes, has its own data
# stream again, so it must be hashed, and re-cloned to share its blocks again.
d2="$WORK/prefilter-diverged"
mkdir -p "$d2"
head -c 65536 /dev/urandom >"$d2/a"
cp -c "$d2/a" "$d2/b"
dd if="$d2/a" of="$d2/b" bs=4096 skip=3 seek=3 count=1 conv=notrunc 2>/dev/null
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d2" --min 1 2>/dev/null)
if ! grep -qxF -- '--stdin' "$d/argv"; then pass "prefilter: a rewritten clone is hashed (nothing withheld, plain walk)"; else fail "prefilter: a rewritten clone was withheld"; fi
case "$out" in
    *"would clone "*) pass "prefilter: a rewritten clone is planned to share again" ;;
    *) fail "prefilter: rewritten clone not planned (got: $out)" ;;
esac

# --exclude is the complete protection for a tree: a clone under it is never
# offered, withheld into a group, or touched, even when its twin is in scope.
d3="$WORK/prefilter-exclude"
mkdir -p "$d3/keep" "$d3/ex"
head -c 65536 /dev/urandom >"$d3/keep/a"
cp -c "$d3/keep/a" "$d3/ex/b"
cp "$d3/keep/a" "$d3/keep/plain"
ib=$(ino "$d3/ex/b")
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d3" --min 1 --exclude '**/ex/**' --apply --verbose 2>&1)
case "$out" in
    *"$d3/ex/b"*) fail "prefilter: an excluded clone appeared in the run (got: $out)" ;;
    *) pass "prefilter: an excluded clone is not in the run" ;;
esac
assert_eq "prefilter: an excluded clone is untouched" "$(ino "$d3/ex/b")" "$ib"

# An --exclude in syntax the prefilter does not read the way fclones does (an
# extended group here) is not left to its guess: the whole run is the plain walk,
# where fclones applies the pattern. first is an independent copy and the group's
# canonical, so a withheld ex/b would be swapped for a clone of it.
d6="$WORK/prefilter-extglob"
mkdir -p "$d6/keep" "$d6/ex"
head -c 65536 /dev/urandom >"$d6/first"
cp "$d6/first" "$d6/keep/a"
cp -c "$d6/keep/a" "$d6/ex/b"
ib=$(ino "$d6/ex/b")
PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d6" --min 1 --exclude '**/@(ex|other)/**' --apply >/dev/null 2>&1
if grep -qxF -- '--stdin' "$d/argv"; then fail "prefilter: an exclude it cannot read still fed fclones a list"; else pass "prefilter: an exclude it cannot read is left to the plain fclones walk"; fi
assert_eq "prefilter: a clone excluded by an extended group is untouched" "$(ino "$d6/ex/b")" "$ib"

# fclones lists a group by path and the apply clones from the first file listed.
# sub/old is the set's oldest file and sorts last, so offering it would make
# plain the canonical and re-clone both existing clones. The plan has to be the
# one a full hash gives, line for line.
d7="$WORK/prefilter-order"
mkdir -p "$d7/sub"
head -c 65536 /dev/urandom >"$d7/sub/old"
cp -c "$d7/sub/old" "$d7/a"
cp "$d7/sub/old" "$d7/plain"
out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d7" --min 1 2>/dev/null)
plain_out=$(PATH="$d/bin:$PATH" "$SCRIPT" --scope "$d7" --min 1 --no-prefilter 2>/dev/null)
assert_eq "prefilter: the canonical is the one a full hash picks" \
    "$(printf '%s\n' "$out" | grep -E '^(would clone|already saved|would reclaim)')" \
    "$(printf '%s\n' "$plain_out" | grep -E '^(would clone|already saved|would reclaim)')"

# ---- fclones' hash cache is on by default, and --no-cache turns it off ----
d4="$WORK/cache"
mkdir -p "$d4/scope"
: >"$d/argv"
if APFS_DEDUPE_FCLONES="$d/bin/fclones" "$SCRIPT" --scope "$d4/scope" >/dev/null 2>&1 \
    && grep -qxF -- '--cache' "$d/argv"; then pass "cache: the pinned scanner receives --cache by default"; else fail "cache: the pinned scanner did not run with --cache"; fi
: >"$d/argv"
if APFS_DEDUPE_FCLONES="$d/bin/fclones" "$SCRIPT" --scope "$d4/scope" --no-cache >/dev/null 2>&1 \
    && [ -s "$d/argv" ] && ! grep -qxF -- '--cache' "$d/argv"; then pass "cache: --no-cache runs the pinned scanner without --cache"; else fail "cache: --no-cache did not run the pinned scanner without --cache"; fi

# ---- which files the prefilter withholds from fclones, and why that is safe ----
if ! sh "$HERE/test_prefilter.sh" "$TREE/lib/apfs-dedupe-engine" "$INJECT"; then FAILED=1; fi

# ---- the engine's reader takes the report and the shared file as fclones and the prefilter wrote them ----
if ! sh "$HERE/test_report.sh" "$INJECT/groups"; then FAILED=1; fi

# ---- what the engine's dry-run plans, leaves alone and counts ----
if ! sh "$HERE/test_apply.sh" "$ENGINE" "$INJECT"; then FAILED=1; fi

# ---- the engine's apply refuses to start where a swap could not be made safely ----
if ! sh "$HERE/test_apply_start.sh" "$ENGINE" "$INJECT"; then FAILED=1; fi

# ---- the file operations a swap is made of ----
if ! sh "$HERE/test_file_ops.sh" "$INJECT"; then FAILED=1; fi

# ---- what the engine's apply prints and leaves on trees it changes ----
if ! sh "$HERE/test_apply_trees.sh" "$ENGINE" "$INJECT"; then FAILED=1; fi

# ---- the engine's swaps under faults, writers and unreliable scans ----
if ! sh "$HERE/test_apply_swap.sh" "$TREE/lib/apfs-dedupe-engine" "$INJECT"; then FAILED=1; fi

# ---- a real run leaves no work files in the tree, and skips its own directory ----
d="$WORK/workdir"
mkdir -p "$d/tree/a" "$d/tree/b"
head -c 65536 /dev/urandom >"$d/tree/a/f"
cp "$d/tree/a/f" "$d/tree/b/f"
sh "$SCRIPT" --scope "$d/tree" --min 1 --apply >/dev/null 2>&1
assert_eq "work dir: private to the user" "$(stat -f '%Lp' "$d/tree/.apfsdedupe-work")" "700"
assert_eq "work dir: empty after a clean run" "$(find "$d/tree/.apfsdedupe-work" -type f | wc -l | tr -d ' ')" "0"
echo planted >"$d/tree/.apfsdedupe-work/kept"
cp "$d/tree/.apfsdedupe-work/kept" "$d/tree/a/also"
sh "$SCRIPT" --scope "$d/tree" --min 1 --apply >"$d/out" 2>&1
assert_eq "work dir: a run does not delete what an earlier run kept" "$(cat "$d/tree/.apfsdedupe-work/kept")" "planted"
case "$(cat "$d/out")" in
    *"left by an interrupted run"*"once no apfs-dedupe run is using this directory"*) pass "work dir: a run reports what is left there" ;;
    *) fail "work dir: leftovers not reported" ;;
esac

# Two applies over one scope would share its work directory, where each keeps
# the originals it has displaced; the second could take the first one's for
# leftovers. The engine holds the directory for the whole apply. Here the first
# apply has swapped its duplicate and holds the displaced original, waiting to
# settle, when a second apply over a separate pair starts: the second stops,
# says why, reports no leftovers and touches nothing. Once the first has ended,
# the second goes ahead.
d="$WORK/work-dir-held"
mkdir -p "$d"
for n in 1 2; do
    head -c 1048576 /dev/urandom >"$d/canon$n"
    cp "$d/canon$n" "$d/dup$n"
done
ino2_before=$(ino "$d/dup2")
# The first apply's first exchange has just put the displaced original in
# the work directory when its hook starts the second.
report "$d/canon1" "$d/dup1" >"$d/in1"
report "$d/canon2" "$d/dup2" >"$d/in2"
mkdir "$d/state"
cat >"$d/state/hook" <<EOF
if [ "\$1 \$2 \$3" = "after renameatx_np 1" ]; then
    stat -f %i "$d/work"/.apfsdedupe-* >"$d/held"
    rc=0
    "$ENGINE" apply --apply --work-dir "$d/work" <"$d/in2" >"$d/second.out" 2>"$d/second.err" || rc=\$?
    echo "\$rc" >"$d/second.rc"
fi
exit 0
EOF
echo renameatx_np >"$d/state/hook-on"
dup1_ino=$(ino "$d/dup1")
rc=0
DYLD_INSERT_LIBRARIES="$INJECT/files.dylib" INJECT_STATE="$d/state" "$ENGINE" apply --apply --work-dir "$d/work" \
    <"$d/in1" >/dev/null 2>&1 || rc=$?
assert_eq "work dir: an apply that starts while another holds originals stops, reporting no leftovers" \
    "$rc:$(cat "$d/held" 2>/dev/null):$(cat "$d/second.rc" 2>/dev/null):$(cat "$d/second.err" 2>/dev/null):$(cat "$d/second.out" 2>/dev/null)" \
    "0:$dup1_ino:0:note: another apfs-dedupe run is applying in this scope (it holds $d/work); this run did nothing.:"
assert_eq "work dir: the stopped apply swapped nothing" "$(ino "$d/dup2")" "$ino2_before"
rc=0
report "$d/canon2" "$d/dup2" | "$ENGINE" apply --apply --work-dir "$d/work" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$d/dup2" ] && [ "$(ino "$d/dup2")" != "$ino2_before" ]; then
    pass "work dir: once the other run has ended, the apply goes ahead"
else
    fail "work dir: the apply did not go ahead once the other run had ended (rc=$rc)"
fi
# Through the wrapper, a stopped apply ends there: no snapshot advice about
# space it did not reclaim, and exit status 0.
d="$WORK/work-dir-held-wrapper"
mkdir -p "$d/bin" "$d/scope/.apfsdedupe-work" "$d/tm"
chmod 700 "$d/scope/.apfsdedupe-work"
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
cat >"$d/bin/tmutil" <<'EOF'
#!/bin/sh
echo com.apple.TimeMachine.2026-12-14-000000.local
EOF
chmod +x "$d/bin/fclones" "$d/bin/tmutil"
hold_flock "$d/scope/.apfsdedupe-work" "$d/holder"
rc=0
err=$(PATH="$d/bin:$PATH" "$SCRIPT" --apply --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
release_flock "$d/holder"
case "$rc:$err" in
    *"snapshots may still hold"*) fail "work dir: a stopped apply still gave the snapshot advice (rc=$rc)" ;;
    0:*"another apfs-dedupe run is applying in this scope"*) pass "work dir: a stopped apply ends the wrapper with status 0 and no snapshot advice" ;;
    *) fail "work dir: the wrapper did not end cleanly on a stopped apply (rc=$rc, got: $err)" ;;
esac

# ---- a reader gone from stdout does not stop the apply's settlement ----
# A pipe whose reader has closed it (an apply piped into head) fails the
# write; the run still settles every swap before it says so. Enough
# duplicates that the plan's lines fill stdout's buffer while swaps wait.
d="$WORK/stdout-gone"
mkdir -p "$d/tree"
printf same >"$d/tree/c"
files="\"$d/tree/c\""
i=0
while [ "$i" -lt 600 ]; do
    i=$((i + 1))
    printf same >"$d/tree/d$i"
    files="$files,\"$d/tree/d$i\""
done
printf '{"groups":[{"files":[%s]}]}' "$files" >"$d/in"
mkfifo "$d/gone"
# The reader closes its end, then says so through the fifo; only then does
# the engine start, so its first write finds no reader.
(
    read -r _ <"$d/gone"
    rc=0
    "$ENGINE" apply --apply --verbose --work-dir "$d/work" <"$d/in" 2>"$d/err" || rc=$?
    echo "$rc" >"$d/rc"
) | {
    exec 0<&-
    echo gone >"$d/gone"
}
shared=0
i=0
while [ "$i" -lt 600 ]; do
    i=$((i + 1))
    [ "$("$INJECT/fileops" shares "$d/tree/c" "$d/tree/d$i")" = "ok shares" ] && shared=$((shared + 1))
done
# shellcheck disable=SC2012  # every name in the work directory is the run's own, plain ASCII
assert_eq "output: a reader gone from stdout leaves every swap settled, and the run says it could not write" \
    "$(cat "$d/rc"):$(tail -n 1 "$d/err"):$(ls -A "$d/work" | wc -l | tr -d ' '):$shared" \
    "1:error: could not write the summary to standard output:0:600"

# ---- the wrapper passes the apply's status on ----
# 71 says a run stopped replacing files because a scan could not be relied
# on; a wrapper that swallowed it would hide the stop from whoever watches
# the job's exit status, which is the only reason 71 exists. 75 is a run that
# found another applying in its scope and did nothing, which is no failure.
# Any other failure is the engine's own status. A stub stands in for the
# engine's apply, in a copy of the tree, and passes every other subcommand to
# the real engine.
d="$WORK/wrapper-status"
mkdir -p "$d/tree/lib" "$d/bin" "$d/scope"
cp "$SCRIPT" "$d/tree/"
cp "$TREE/lib/"*.sh "$d/tree/lib/"
cat >"$d/tree/lib/apfs-dedupe-engine" <<EOF
#!/bin/sh
[ "\$1" = apply ] || exec "$ENGINE" "\$@"
exit "\$(cat "$d/status")"
EOF
cat >"$d/bin/fclones" <<'EOF'
#!/bin/sh
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
cat >"$d/bin/tmutil" <<'EOF'
#!/bin/sh
echo com.apple.TimeMachine.2026-12-14-000000.local
EOF
chmod +x "$d/tree/lib/apfs-dedupe-engine" "$d/bin/fclones" "$d/bin/tmutil"
# The snapshot advice follows only an apply that finished.
for case in "0|0|advice" "71|71|" "75|0|" "1|1|" "2|2|" "70|70|"; do
    echo "${case%%|*}" >"$d/status"
    rc=0
    err=$(PATH="$d/bin:$PATH" "$d/tree/apfs-dedupe.sh" --apply --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
    advice=""
    case "$err" in
        *"snapshots may still hold"*) advice=advice ;;
    esac
    want=${case#*|}
    assert_eq "wrapper status: an apply that exits ${case%%|*} ends the wrapper with ${want%|*}" "$rc|$advice" "$want"
done

# Mode bits are not the whole of privacy: an ACL entry, set on the directory or
# inherited when it was made, can let another user add, rename or remove entries
# in a 0700 directory that a root run moves other users' files through. Such a
# work directory is refused and its ACL left as it is, both for one that already
# exists and for one the run makes under a directory with an inheritable entry.
d="$WORK/acl-workdir"
mkdir -m 700 "$d"
chmod +a "everyone allow list,add_file,delete_child" "$d"
rc=0
err=$(printf '{"groups":[]}' | "$ENGINE" apply --apply --work-dir "$d" 2>&1) || rc=$?
# shellcheck disable=SC2012  # ls -le is how the shell reads a directory's ACL
acl_after=$(ls -led "$d" | tail -n +2)
case "$rc:$err" in
    1:*"work directory has ACL entries"*) pass "work dir: one with an ACL entry is refused" ;;
    *) fail "work dir: one with an ACL entry was not refused (rc=$rc, error=$err)" ;;
esac
case "$acl_after" in
    *"allow list,add_file,delete_child"*) pass "work dir: a refused directory keeps its ACL" ;;
    *) fail "work dir: a refused directory lost its ACL (got: $acl_after)" ;;
esac
d="$WORK/acl-parent"
mkdir "$d"
chmod +a "everyone allow list,add_file,delete_child,directory_inherit" "$d"
rc=0
err=$(printf '{"groups":[]}' | "$ENGINE" apply --apply --work-dir "$d/work" 2>&1) || rc=$?
case "$rc:$err" in
    1:*"work directory has ACL entries"*) pass "work dir: one that inherits an ACL entry is refused" ;;
    *) fail "work dir: one that inherits an ACL entry was not refused (rc=$rc, error=$err)" ;;
esac

# An ACL that cannot be read is not taken as no ACL: the run stops on the error.
# The owner is denied reading the directory's security record, so the read
# itself fails.
d="$WORK/acl-unreadable"
mkdir -m 700 "$d"
chmod +a "user:$(id -un) deny readsecurity" "$d"
rc=0
err=$(printf '{"groups":[]}' | "$ENGINE" apply --apply --work-dir "$d" 2>&1) || rc=$?
chmod -N "$d"
case "$rc:$err" in
    1:*"cannot use work directory $d"*"Permission denied"*) pass "work dir: one whose ACL cannot be read is refused, with the read error" ;;
    *) fail "work dir: one whose ACL cannot be read was not refused (rc=$rc, error=$err)" ;;
esac

# Displaced files may hold other users' data. Reject a pre-existing work
# directory whose permissions would expose those files.
d="$WORK/shared-workdir"
mkdir "$d"
chmod 755 "$d"
rc=0
err=$(printf '{"groups":[]}' | "$ENGINE" apply --apply --work-dir "$d" 2>&1) || rc=$?
case "$rc:$err" in
    1:*"work directory is not private to this user"*)
        pass "work dir: a pre-existing non-private directory is refused"
        ;;
    *) fail "work dir: non-private directory not refused (rc=$rc, error=$err)" ;;
esac

# ---- an inner scope behind an unlistable directory is still scanned ----
# A prefilter that reached a scope nested in another only through the outer
# walk would stop at a directory that can be entered but not listed, and never
# scan the inner scope. The clone pair in the outer tree is what makes
# the prefilter hand fclones a list instead of the scopes.
d="$WORK/gated-scope"
mkdir -p "$d/outer/gate/inner"
head -c 65536 /dev/urandom >"$d/outer/c1"
cp -c "$d/outer/c1" "$d/outer/c2"
head -c 65536 /dev/urandom >"$d/outer/gate/inner/d1"
cp "$d/outer/gate/inner/d1" "$d/outer/gate/inner/d2"
chmod 111 "$d/outer/gate"
out=$("$SCRIPT" --scope "$d/outer" --scope "$d/outer/gate/inner" --min 1 2>/dev/null) || true
chmod 755 "$d/outer/gate"
case "$out" in
    *"would clone $d/outer/gate/inner/d1 -> $d/outer/gate/inner/d2"*) pass "multi-scope: an inner scope behind an unlistable directory is scanned" ;;
    *) fail "multi-scope: an inner scope behind an unlistable directory was not scanned (got: $out)" ;;
esac

# ---- repeatable --scope dedupes across multiple directories on one volume ----
# Real fclones + real clonefile: two scoped directories with an identical file
# each, plus a third unscoped sibling holding another copy. Dry-run and --apply
# must dedupe across the two scopes, leave the unscoped sibling untouched, keep
# the work directory under the first scope, and let the prefilter withhold the
# cross-scope clone on a re-run.
d="$WORK/multi-scope"
mkdir -p "$d/first" "$d/second" "$d/outside"
head -c 1048576 /dev/urandom >"$d/first/blob.bin"
cp "$d/first/blob.bin" "$d/second/blob.bin"
cp "$d/first/blob.bin" "$d/outside/blob.bin"
a_before=$(ino "$d/first/blob.bin")
b_before=$(ino "$d/second/blob.bin")
out_before=$(ino "$d/outside/blob.bin")
dry=$("$SCRIPT" --scope "$d/first" --scope="$d/second" --min 1 2>/dev/null)
case "$dry" in
    *"would clone"*"across 1 files"*) pass "multi-scope: dry-run plans the cross-scope duplicate only" ;;
    *) fail "multi-scope: dry-run missed the cross-scope duplicate or included outside (got: $dry)" ;;
esac
"$SCRIPT" --apply --scope "$d/first" --scope="$d/second" --min 1 >/dev/null 2>&1
if cmp -s "$d/first/blob.bin" "$d/second/blob.bin" \
    && { [ "$(ino "$d/first/blob.bin")" != "$a_before" ] || [ "$(ino "$d/second/blob.bin")" != "$b_before" ]; }; then
    pass "multi-scope: apply clones the duplicate across both scopes"
else
    fail "multi-scope: apply did not clone across scopes"
fi
assert_eq "multi-scope: unscoped sibling left untouched" "$(ino "$d/outside/blob.bin")" "$out_before"
if [ -d "$d/first/.apfsdedupe-work" ] && [ ! -e "$d/second/.apfsdedupe-work" ]; then
    pass "multi-scope: work directory sits under the first scope"
else
    fail "multi-scope: unexpected work directory placement"
fi
rerun=$("$SCRIPT" --scope "$d/first" --scope="$d/second" --min 1 2>/dev/null)
case "$rerun" in
    *"not re-hashed: 1 files"*"already saved by earlier clones:"*"across 1 files"*)
        pass "multi-scope: prefilter withholds cross-scope clones on a re-run"
        ;;
    *) fail "multi-scope: re-run did not withhold cross-scope clone (got: $rerun)" ;;
esac

# ---- repeatable --scope with spaces and interleaved --exclude survives whole --
# Stub fclones to record its argv, invoke from a cwd containing a decoy match,
# and verify both spaced scopes and interleaved excludes arrive unsplit and
# unexpanded.
d="$WORK/multi-scope-argv"
mkdir -p "$d/bin" "$d/dir one" "$d/dir two"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
chmod +x "$d/bin/fclones"
touch "$d/dir one/decoy.log"
real_one=$(cd -- "$d/dir one" && pwd -P)
real_two=$(cd -- "$d/dir two" && pwd -P)
(cd "$d/dir one" && PATH="$d/bin:$PATH" "$SCRIPT" \
    --scope "$d/dir one" --exclude 'App Support' \
    --scope="$d/dir two" --exclude '*.log') >/dev/null 2>&1 || true
if grep -qxF "$real_one" "$d/argv" 2>/dev/null \
    && grep -qxF "$real_two" "$d/argv" 2>/dev/null \
    && grep -qxF 'App Support' "$d/argv" 2>/dev/null \
    && grep -qxF '*.log' "$d/argv" 2>/dev/null; then
    pass "multi-scope: spaced scopes and interleaved --exclude survive whole"
else
    fail "multi-scope: argv mangled (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi

# ---- multi-scope validation: root guard, missing, empty, dangling, cross-vol --
# Every scope must pass the root guard, existence check, and same-volume check;
# empty --scope= must not silently fall back to cwd, and a dangling --scope at
# the end of argv must not consume a previously rotated flag.
d="$WORK/multi-scope-guards"
mkdir -p "$d/ok"
rc=0
err=$(PATH=/usr/bin:/bin "$SCRIPT" --scope "$d/ok" --scope / 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "multi-scope: accepted / as a second --scope" ;;
    *"refusing to dedupe '/' "*) pass "multi-scope: root guard refuses / even as a second scope" ;;
    *) fail "multi-scope: unexpected error for second scope / (rc=$rc, err=$err)" ;;
esac
rc=0
err=$("$SCRIPT" --scope "$d/ok" --scope "$d/missing" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "multi-scope: accepted nonexistent second --scope" ;;
    *"scope not found"*) pass "multi-scope: nonexistent second scope is refused" ;;
    *) fail "multi-scope: unexpected error for missing scope (rc=$rc, err=$err)" ;;
esac
rc=0
err=$("$SCRIPT" --scope= 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "multi-scope: empty --scope= silently succeeded" ;;
    *"scope not found"*) pass "multi-scope: empty --scope= is refused" ;;
    *) fail "multi-scope: unexpected error for empty --scope= (rc=$rc, err=$err)" ;;
esac
rc=0
err=$(PATH=/usr/bin:/bin "$SCRIPT" --exclude '*.log' --scope 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "multi-scope: dangling --scope was accepted (consumed a rotated arg)" ;;
    *"--scope needs a PATH"*) pass "multi-scope: dangling --scope after another flag is refused" ;;
    *) fail "multi-scope: unexpected error for a dangling --scope (rc=$rc, err=$err)" ;;
esac
# /dev is devfs on macOS, always a different st_dev from the APFS data volume.
rc=0
err=$("$SCRIPT" --scope "$d/ok" --scope /dev 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "multi-scope: accepted scopes on different filesystems" ;;
    *"same volume"*) pass "multi-scope: cross-volume scopes are refused" ;;
    *) fail "multi-scope: unexpected error for cross-volume scopes (rc=$rc, err=$err)" ;;
esac

# ---- a filesystem that cannot clone must not produce a clone plan ----
d="$WORK/non-apfs"
mkdir -p "$d/mounted disk"
/usr/bin/hdiutil create -quiet -size 64m -fs 'MS-DOS FAT32' -volname DEDUPE_TEST "$d/fat.dmg"
/usr/bin/hdiutil attach -quiet -nobrowse -mountpoint "$d/mounted disk" "$d/fat.dmg"
FAT_MOUNT="$d/mounted disk"
s="$FAT_MOUNT/scope"
mkdir "$s"
head -c 4096 /dev/urandom >"$s/canon"
cp "$s/canon" "$s/dup"
rc=0
out=$("$SCRIPT" --scope "$s" --min 1 --no-cache 2>&1) || rc=$?
case "$rc:$out" in
    *"Scanning "* | *"would reclaim:"*) fail "non-APFS: dry-run started scanning (got: $out)" ;;
    1:*"$s"*"msdos"*"APFS"*) pass "non-APFS: dry-run refuses FAT32, naming the scope and filesystem" ;;
    *) fail "non-APFS: unexpected response (rc=$rc, got: $out)" ;;
esac
expect_unschedulable "uses msdos. An APFS volume is required." \
    "$TREE/install-daily.sh" --print --scope "$s"
/usr/bin/hdiutil detach -quiet "$FAT_MOUNT"
FAT_MOUNT=""

# A scope's name is any account's to choose, and the engine names it in its
# message: a newline in it must not start a line of its own in the log.
rc=0
err=$("$TREE/lib/apfs-dedupe-engine" require-apfs "$d/gone
error: forged" 2>&1) || rc=$?
assert_eq "non-APFS: a newline in a scope's name stays escaped in the message" "$rc:$err" \
    "1:error: cannot determine filesystem for scope $d/gone\\nerror: forged: No such file or directory"

# A scope whose filesystem cannot be read is refused, never taken for APFS.
# The failure comes from a library dyld loads into the engine, run directly
# because /bin/sh would drop the variable; WORK is on APFS, so the scope
# passes unless the library took effect.
rc=0
err=$(DYLD_INSERT_LIBRARIES="$INJECT/statfs_eio.dylib" "$TREE/lib/apfs-dedupe-engine" require-apfs "$WORK" 2>&1) || rc=$?
assert_eq "non-APFS: a scope whose filesystem cannot be read is refused" "$rc:$err" \
    "1:error: cannot determine filesystem for scope $WORK: Input/output error"

# ---- a copy without src/ whose engine is missing says so, in one line ----
# It has no source to build, as a Homebrew keg or the system job's copy.
d="$WORK/unbuilt"
mkdir -p "$d/lib" "$d/scope"
cp "$TREE/apfs-dedupe.sh" "$TREE/install-daily.sh" "$d/"
cp "$TREE/lib/"*.sh "$d/lib/"
unbuilt="1:error: the engine ($d/lib/apfs-dedupe-engine) is missing from this installed copy; install apfs-dedupe again."
rc=0
err=$("$d/apfs-dedupe.sh" --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
assert_eq "unbuilt: the wrapper says to install again" "$rc:$err" "$unbuilt"
rc=0
err=$("$d/install-daily.sh" --print --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
assert_eq "unbuilt: the installer says to install again" "$rc:$err" "$unbuilt"

# ---- a checkout builds its engine when it is missing or older than its source ----
# After a clone, or a pull that changed the source, the engine is not a build
# of the source beside it, and the run builds it with the checkout's make and
# goes on. The rest of the suite runs a copy without src/, which has nothing
# to compare with and is not checked.
d="$WORK/stale"
mkdir -p "$d/lib" "$d/scope"
cp "$TREE/apfs-dedupe.sh" "$TREE/install-daily.sh" "$d/"
cp "$TREE/lib/"*.sh "$d/lib/"
cp -R "$HERE/../src" "$HERE/../Makefile" "$d/"
building="note: building the engine in $d (make)."
# fresh_engine: whether the engine is there and no build input is newer.
fresh_engine() {
    [ -x "$d/lib/apfs-dedupe-engine" ] \
        && [ -z "$(find "$d/Makefile" "$d/src" -type f -newer "$d/lib/apfs-dedupe-engine")" ]
}
rc=0
err=$("$d/apfs-dedupe.sh" --scope "$d/scope" --no-cache 2>&1 >/dev/null) || rc=$?
assert_eq "stale: a checkout without an engine builds it first and runs" \
    "$rc:$(printf '%s\n' "$err" | head -n 1):$(fresh_engine && echo fresh)" "0:$building:fresh"
# Only the build's inputs count: a file Finder or an editor leaves under src/
# after the build, or a new directory there, would otherwise start a build
# on every run, the scheduled one included.
# Dated after the build, whatever the clock's resolution.
: >"$d/src/.DS_Store"
: >"$d/src/quote.c~"
mkdir "$d/src/notes"
touch -t 203001010000 "$d/src/.DS_Store" "$d/src/quote.c~" "$d/src/notes" "$d/src"
rc=0
err=$("$d/apfs-dedupe.sh" --scope "$d/scope" --no-cache 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    "0:"*"$building"*) fail "stale: a file under src/ that is not a build input started a build" ;;
    "0:"*) pass "stale: a file under src/ that is not a build input builds nothing" ;;
    *) fail "stale: the run after the build failed (rc=$rc, got: $err)" ;;
esac
rm -r "$d/src/.DS_Store" "$d/src/quote.c~" "$d/src/notes"
# A header is a build input: the engine dated between the rest of the
# source and the header is older than its source by the header alone. The
# source is unchanged, so the build that follows gives the same bytes: the
# engine names no build of its own, as a file name in its signature would.
cp "$d/lib/apfs-dedupe-engine" "$d/first-build"
find "$d/Makefile" "$d/src" -type f -exec touch -t 202001010000 {} +
touch -t 202101010000 "$d/lib/apfs-dedupe-engine"
touch -t 202201010000 "$d/src/quote.h"
rc=0
err=$("$d/install-daily.sh" --print --scope "$d/scope" 2>&1 >/dev/null) || rc=$?
assert_eq "stale: a header changed after the build has the installer build the engine" \
    "$rc:$err:$(fresh_engine && echo fresh)" "0:$building:fresh"
if cmp -s "$d/first-build" "$d/lib/apfs-dedupe-engine"; then
    pass "stale: a build of unchanged source is the same bytes"
else
    fail "stale: a build of unchanged source is not the same bytes"
fi
# A header written while the engine is compiling, as a pull can, would leave
# an engine built partly from the old source, so that build is refused, the
# earlier engine stays, and the next run builds. The stand-in compiler writes
# the header.
cat >"$d/cc" <<EOF
#!/bin/sh
touch "$d/src/quote.h"
exec /usr/bin/clang "\$@"
EOF
chmod +x "$d/cc"
# By inode, not bytes: a rebuild of the same source is the same bytes, but a
# build renamed over the engine is a new file.
inode=$(stat -f %i "$d/lib/apfs-dedupe-engine")
make_err=$(make -s -C "$d" CC="$d/cc" all 2>&1 >/dev/null) && make_err="built: $make_err"
[ "$(stat -f %i "$d/lib/apfs-dedupe-engine")" = "$inode" ] && kept=kept || kept=replaced
rc=0
err=$("$d/apfs-dedupe.sh" --scope "$d/scope" --no-cache 2>&1 >/dev/null) || rc=$?
assert_eq "stale: a build whose header changed while it compiled is refused, and the next run builds" \
    "$(printf '%s\n' "$make_err" | head -n 1):$kept:$(find "$d/lib" -name '.engine-build.*' | wc -l | tr -d ' '):$rc:$(printf '%s\n' "$err" | head -n 1):$(fresh_engine && echo fresh)" \
    "error: a source file changed while the engine was building; run again.:kept:0:0:$building:fresh"
# A build that fails says so after make's own error and stops the run.
printf '#error broken on purpose\n' >>"$d/src/quote.c"
rc=0
err=$("$d/apfs-dedupe.sh" --scope "$d/scope" --no-cache 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    "1:$building"*"broken on purpose"*"error: the engine could not be built (above); fix that, or run make in $d to see it again.")
        pass "stale: a build that fails stops the run with make's error and one line"
        ;;
    *) fail "stale: a build that fails did not stop the run as it should (rc=$rc, got: $err)" ;;
esac
assert_eq "stale: a build that fails leaves nothing of its own in lib/" \
    "$(find "$d/lib" -name '.engine-build.*' | wc -l | tr -d ' ')" "0"

# ---- install-daily.sh repeatable --scope reaches fclones whole & checks vol ---
d="$WORK/install-multi-scope"
mkdir -p "$d/bin" "$d/dir one" "$d/R&D"
cat >"$d/bin/fclones" <<EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done > "$d/argv"
printf '{"header":{"stats":{}},"groups":[]}\n'
EOF
cat >"$d/bin/pmset" <<'EOF'
#!/bin/sh
echo "Now drawing from 'AC Power'"
EOF
chmod +x "$d/bin/fclones" "$d/bin/pmset"
rc=0
"$TREE/install-daily.sh" --print \
    --scope "$d/dir one" --scope="$d/R&D" >"$d/job.plist" || rc=$?
assert_eq "install multi-scope: --print accepts both --scope spellings" "$rc" "0"
if plutil -lint "$d/job.plist" >/dev/null 2>&1; then
    pass "install multi-scope: the rendered job is a valid plist"
else
    fail "install multi-scope: the rendered job is not a valid plist"
fi
(
    i=0
    set --
    while arg=$(plutil -extract "ProgramArguments.$i" raw -o - "$d/job.plist" 2>/dev/null); do
        set -- "$@" "$arg"
        i=$((i + 1))
    done
    PATH="$d/bin:$PATH" "$@"
) >/dev/null 2>&1 || true
real_one=$(cd -- "$d/dir one" && pwd -P)
real_rd=$(cd -- "$d/R&D" && pwd -P)
if grep -qxF -- "$real_one" "$d/argv" 2>/dev/null \
    && grep -qxF -- "$real_rd" "$d/argv" 2>/dev/null; then
    pass "install multi-scope: spaced and '&' scopes reach fclones whole"
else
    fail "install multi-scope: scopes mangled (argv: $(tr '\n' '|' <"$d/argv" 2>/dev/null))"
fi
rc=0
err=$("$TREE/install-daily.sh" --print --scope "$d/dir one" --scope /dev 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    0:*) fail "install multi-scope: accepted cross-volume scopes" ;;
    *"same volume"*) pass "install multi-scope: cross-volume scopes are refused" ;;
    *) fail "install multi-scope: unexpected error for cross-volume scopes (rc=$rc, err=$err)" ;;
esac

# ---- the first scope is never at or inside fclones' hash cache ----
# The first scope holds the apply's work directory, where an interrupted run can
# leave displaced originals, and a cache is throwaway by nature, so a first
# scope there is refused, by the wrapper and at install time. Only the
# first scope places the work directory, so a later one there is fine.
d="$WORK/scope-in-cache"
fc="$d/home/Library/Caches/fclones"
mkdir -p "$fc/sub" "$d/other"
for scope in "$fc" "$fc/sub" "$d/home/Library/Caches/fclones/."; do
    rc=0
    err=$("$SCRIPT" --scope "$scope" 2>&1 >/dev/null) || rc=$?
    case "$rc:$err" in
        1:*"refusing"*"first scope"*"hash cache"*) pass "scope in cache: the wrapper refuses $scope" ;;
        *) fail "scope in cache: the wrapper accepted $scope (rc=$rc, got: $err)" ;;
    esac
    rc=0
    err=$("$TREE/install-daily.sh" --print --scope "$scope" 2>&1 >/dev/null) || rc=$?
    case "$rc:$err" in
        1:*"refusing"*"first scope"*"hash cache"*) pass "scope in cache: the installer refuses $scope" ;;
        *) fail "scope in cache: the installer accepted $scope (rc=$rc, got: $err)" ;;
    esac
done
# Through a symlink, and, where the volume ignores case, typed in another case.
ln -s "$fc/sub" "$d/link"
rc=0
err=$("$SCRIPT" --scope "$d/link" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: a symlink into the cache is refused" ;;
    *) fail "scope in cache: a symlink into the cache was accepted (rc=$rc, got: $err)" ;;
esac
if [ -d "$d/home/library/caches/FCLONES" ]; then
    rc=0
    err=$("$SCRIPT" --scope "$d/home/library/caches/FCLONES" 2>&1 >/dev/null) || rc=$?
    case "$rc:$err" in
        1:*"refusing"*) pass "scope in cache: the cache typed in another case is refused" ;;
        *) fail "scope in cache: the cache typed in another case was accepted (rc=$rc, got: $err)" ;;
    esac
fi
rc=0
"$SCRIPT" --scope "$d/other" --scope "$fc/sub" >/dev/null 2>&1 || rc=$?
assert_eq "scope in cache: a later scope inside the cache is accepted" "$rc" "0"
# A Caches directory that is a link elsewhere: the cache's real path is under
# the link's target, where no path test can see it, so it is resolved.
mkdir -p "$d/link-home/Library" "$d/store/fclones/sub"
ln -s "$d/store" "$d/link-home/Library/Caches"
rc=0
err=$(HOME="$d/link-home" "$SCRIPT" --scope "$d/store/fclones/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: the wrapper refuses the real path of a linked cache" ;;
    *) fail "scope in cache: the wrapper accepted the real path of a linked cache (rc=$rc, got: $err)" ;;
esac
rc=0
err=$(HOME="$d/link-home" "$TREE/install-daily.sh" --print --scope "$d/store/fclones/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: the installer refuses the real path of a linked cache" ;;
    *) fail "scope in cache: the installer accepted the real path of a linked cache (rc=$rc, got: $err)" ;;
esac
# The same cache through a relative HOME, as fclones takes it.
rc=0
err=$(cd "$d" && HOME=link-home "$SCRIPT" --scope "$d/store/fclones/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: a relative HOME's linked cache is refused" ;;
    *) fail "scope in cache: a relative HOME's linked cache was accepted (rc=$rc, got: $err)" ;;
esac
# A relative HOME that starts with a dash is still a path, to both entry points.
mkdir -p "$d/-link-home/Library"
ln -s "$d/store" "$d/-link-home/Library/Caches"
rc=0
err=$(cd "$d" && HOME=-link-home "$SCRIPT" --scope "$d/store/fclones/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: the wrapper refuses a dash-led relative HOME's cache" ;;
    *) fail "scope in cache: the wrapper accepted a dash-led relative HOME's cache (rc=$rc, got: $err)" ;;
esac
rc=0
err=$(cd "$d" && HOME=-link-home "$TREE/install-daily.sh" --print --scope "$d/store/fclones/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: the installer refuses a dash-led relative HOME's cache" ;;
    *) fail "scope in cache: the installer accepted a dash-led relative HOME's cache (rc=$rc, got: $err)" ;;
esac
# Through the firmlinked data-volume path to the same directory.
data_alias="/System/Volumes/Data$d/store/fclones/sub"
if [ -d "$data_alias" ]; then
    rc=0
    err=$(HOME="$d/link-home" "$SCRIPT" --scope "$data_alias" 2>&1 >/dev/null) || rc=$?
    case "$rc:$err" in
        1:*"refusing"*) pass "scope in cache: the cache through the data volume's path is refused" ;;
        *) fail "scope in cache: the cache through the data volume's path was accepted (rc=$rc, got: $err)" ;;
    esac
fi
# A link on fclones itself, below a real Caches directory.
mkdir -p "$d/fc-link-home/Library/Caches" "$d/elsewhere/sub"
ln -s "$d/elsewhere" "$d/fc-link-home/Library/Caches/fclones"
rc=0
err=$(HOME="$d/fc-link-home" "$TREE/install-daily.sh" --print --scope "$d/elsewhere/sub" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: a cache that is itself a link is refused at its target" ;;
    *) fail "scope in cache: a cache that is itself a link was accepted at its target (rc=$rc, got: $err)" ;;
esac
# A path that is not valid in the caller's locale (UTF-8 bytes under EUC-JP)
# must neither slip past the check nor fail a scope outside the cache.
emoji=$(printf '\360\237\230\200')
mkdir -p "$d/$emoji/Library/Caches/fclones" "$d/$emoji/plain"
rc=0
err=$(LC_ALL=ja_JP.eucJP "$SCRIPT" --scope "$d/$emoji/Library/Caches/fclones" 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "scope in cache: the check holds for a path the locale cannot decode" ;;
    *) fail "scope in cache: a path the locale cannot decode slipped past (rc=$rc, got: $err)" ;;
esac
rc=0
LC_ALL=ja_JP.eucJP "$TREE/install-daily.sh" --print --scope "$d/$emoji/plain" >/dev/null 2>&1 || rc=$?
assert_eq "scope in cache: the installer accepts a scope the locale cannot decode outside the cache" "$rc" "0"
# An uninstall is never refused for the scope its job was installed with, here
# one inside the cache or one since removed, whichever side of --uninstall it
# is on. A stub launchctl and a scratch HOME keep it off the real agent.
mkdir -p "$d/bin"
agent_domain="gui/$(id -u)"
agent_service="$agent_domain/com.curlewlabs.apfs-dedupe.daily"
cat >"$d/bin/launchctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$d/launchctl.log"
case "\$1:\$2:\${UNINSTALL_TEST_STATE:-}" in
    bootout:$agent_service:?*) printf '%s\n' 'Boot-out failed: 5' >&2; exit 5 ;;
    print:$agent_service:loaded | print:$agent_domain:ambiguous) exit 0 ;;
    print:$agent_service:unknown) exit 5 ;;
    print:$agent_service:no-domain | print:$agent_domain:missing-gui) exit 112 ;;
    print:$agent_service:headless | print:$agent_domain:headless | print:$agent_service:ambiguous | print:$agent_service:missing-gui) exit 125 ;;
    print:*) exit 113 ;;
esac
EOF
chmod +x "$d/bin/launchctl"
for order in scope-first uninstall-first; do
    mkdir -p "$d/uhome/Library/LaunchAgents"
    : >"$d/uhome/Library/LaunchAgents/com.curlewlabs.apfs-dedupe.daily.plist"
    rm -f "$d/launchctl.log"
    rc=0
    if [ "$order" = scope-first ]; then
        out=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --scope "$fc/sub" --scope "$d/gone" --uninstall 2>&1) || rc=$?
    else
        out=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --uninstall --scope "$d/gone" --scope "$fc/sub" 2>&1) || rc=$?
    fi
    if [ "$rc" -eq 0 ] && grep -q '^bootout ' "$d/launchctl.log" 2>/dev/null \
        && [ ! -e "$d/uhome/Library/LaunchAgents/com.curlewlabs.apfs-dedupe.daily.plist" ]; then
        pass "scope in cache: an uninstall given its job's scopes still unloads it ($order)"
    else
        fail "scope in cache: an uninstall given its job's scopes was refused ($order; rc=$rc, got: $out)"
    fi
done
# An uninstall removes fclones' hash cache files from $HOME under the run's lock
# and by name, leaving the directory and anything else in it, and nothing while
# a run holds it. It says which, and that the log stays.
uc="$d/uhome/Library/Caches/fclones"
fill_uninstall_cache() {
    mkdir -p "$uc/blobs"
    printf 'conf\n' >"$uc/conf"
    printf 'db\n' >"$uc/db"
    printf 'snap\n' >"$uc/snap.0000000000000001"
}
uninstall() {
    rc=0
    out=$(UNINSTALL_TEST_STATE="${1:-}" \
        HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --uninstall 2>&1) || rc=$?
}
# Keep the plist and its cache while an apply job may still be running.
agent_plist="$d/uhome/Library/LaunchAgents/com.curlewlabs.apfs-dedupe.daily.plist"
for state in loaded unknown ambiguous headless; do
    : >"$agent_plist"
    fill_uninstall_cache
    uninstall "$state"
    if [ "$rc" -ne 0 ] && [ -f "$agent_plist" ] && [ -f "$uc/db" ]; then
        case "$out" in
            *'Boot-out failed: 5'*) pass "uninstall: keeps the plist and cache when launchd status is $state" ;;
            *) fail "uninstall: did not report the bootout error ($out)" ;;
        esac
    else
        fail "uninstall: reported removal or deleted job state when launchd status is $state (rc=$rc, $out)"
    fi
done
for state in absent no-domain missing-gui; do
    : >"$agent_plist"
    fill_uninstall_cache
    uninstall "$state"
    if [ "$rc" -eq 0 ] && [ ! -e "$agent_plist" ] && [ ! -e "$uc/db" ]; then
        pass "uninstall: removes an inactive job and its cache ($state)"
    else
        fail "uninstall: could not remove the inactive job ($state, rc=$rc, $out)"
    fi
done
# A privileged per-user action must stop before reaching the caller's tools
# or touching the job and cache from the preserved home.
root_case="$d/root-refusal"
mkdir -p "$root_case/bin" "$root_case/lib"
cp "$TREE/apfs-dedupe.sh" "$root_case/"
cp "$TREE/lib/"*.sh "$root_case/lib/"
# Substitute only the system UID query in the scratch copy. Do not put a
# test override in the shipped commands or run the fixture under sudo.
sed 's|/usr/bin/id -u|printf "%s\\n" 0|' "$TREE/install-daily.sh" >"$root_case/install-daily.sh"
cat >"$root_case/bin/id" <<EOF
#!/bin/sh
printf '%s\n' id >>"$root_case/calls"
printf '%s\n' 0
EOF
chmod +x "$root_case/bin/id"

expect_root_refusal() {
    action=$1 want=$2
    shift 2
    : >"$root_case/calls"
    rm -f "$d/launchctl.log"
    rc=0
    err=$(HOME="$d/uhome" PATH="$root_case/bin:$d/bin:$PATH" \
        /bin/sh "$root_case/install-daily.sh" "$@" 2>&1 >"$root_case/stdout") || rc=$?
    case "$rc:$err" in
        1:*"$want"*) pass "installer root refusal: $action reports the refusal" ;;
        *) fail "installer root refusal: $action gave rc=$rc, stderr: $err" ;;
    esac
    assert_eq "installer root refusal: $action skips caller tools" "$(cat "$root_case/calls")" ""
    if [ -s "$root_case/stdout" ] || [ -e "$d/launchctl.log" ]; then
        fail "installer root refusal: $action emitted output or reached launchctl"
    fi
}
expect_root_refusal install "error: run this as your normal user, not root."
[ ! -e "$agent_plist" ] || fail "installer root refusal: install wrote a plist"
expect_root_refusal preview "error: run this as your normal user, not root." --print
[ ! -e "$agent_plist" ] || fail "installer root refusal: preview wrote a plist"

printf '%s\n' 'staged agent' >"$agent_plist"
fill_uninstall_cache
cp -R "$uc" "$root_case/cache"
cp "$agent_plist" "$root_case/agent.plist"
expect_root_refusal uninstall "error: uninstall the per-user agent as the account that installed it." --uninstall
if cmp -s "$root_case/agent.plist" "$agent_plist" && diff -qr "$root_case/cache" "$uc" >/dev/null; then
    pass "installer root refusal: uninstall keeps the caller's agent and cache"
else
    fail "installer root refusal: uninstall changed the caller's agent or cache"
fi

fill_uninstall_cache
uninstall
case "$rc:$out" in
    0:*"Removed the fclones hash cache files at $uc."*"The log, $d/uhome/Library/Logs/apfs-dedupe.log, was left in place."*) pass "uninstall: removes the hash cache and says the log stays" ;;
    *) fail "uninstall: did not say it removed the hash cache (rc=$rc, got: $out)" ;;
esac
fill_uninstall_cache
printf 'mine\n' >"$uc/mine"
uninstall
if [ "$(entries "$uc")" = "blobs mine " ]; then pass "uninstall: only fclones' files go"; else fail "uninstall: left or removed the wrong entries ($(entries "$uc"))"; fi
fill_uninstall_cache
hold_flock "$uc" "$d/uc-lock"
uninstall
release_flock "$d/uc-lock"
case "$rc:$out" in
    0:*"The fclones hash cache at $uc was left in place (a run is using it); run the uninstall again once it has finished"*) pass "uninstall: a cache a run holds is left, saying so" ;;
    *) fail "uninstall: a cache a run holds was not reported (rc=$rc, got: $out)" ;;
esac
assert_eq "uninstall: a cache a run holds keeps its files" "$(entries "$uc")" "blobs conf db mine snap.0000000000000001 "
# The last action given wins, and only an uninstall skips the scopes: a print
# after --uninstall still checks and renders them, and the default when none.
rc=0
out=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --uninstall --scope "$d/other" --print 2>/dev/null) || rc=$?
real_other=$(cd -- "$d/other" && pwd -P)
case "$rc:$out" in
    0:*"<string>$real_other</string>"*) pass "install: a print after --uninstall keeps its scope" ;;
    *) fail "install: a print after --uninstall lost its scope (rc=$rc, got: $out)" ;;
esac
rc=0
out=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --uninstall --print 2>/dev/null) || rc=$?
real_uhome=$(cd -- "$d/uhome" && pwd -P)
case "$rc:$out" in
    0:*"<string>--scope</string>"*"<string>$real_uhome</string>"*) pass "install: a print after --uninstall gets the default scope" ;;
    *) fail "install: a print after --uninstall has no default scope (rc=$rc, got: $out)" ;;
esac
rc=0
err=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" --uninstall --scope "$fc/sub" --print 2>&1 >/dev/null) || rc=$?
case "$rc:$err" in
    1:*"refusing"*) pass "install: a print after --uninstall still refuses a scope in the cache" ;;
    *) fail "install: a print after --uninstall accepted a scope in the cache (rc=$rc, got: $err)" ;;
esac
# An option with nothing after it says so, uninstalling or not, and after a
# scope too, whose path is queued at the end of the arguments and must not be
# taken for the missing value. An uninstall that fails this way unloads nothing.
expect_install_refusal() { # Rejected arguments must neither render nor change a job.
    want=$1
    shift
    rm -f "$d/launchctl.log"
    rc=0
    err=$(HOME="$d/uhome" PATH="$d/bin:$PATH" "$TREE/install-daily.sh" "$@" 2>&1 >"$d/refused.plist") || rc=$?
    case "$rc:$err" in
        0:*) fail "install: '$*' was accepted" ;;
        *"$want"*)
            if [ -e "$d/launchctl.log" ] || [ -e "$agent_plist" ] || [ -s "$d/refused.plist" ]; then
                fail "install: '$*' left job output or state"
            else
                pass "install: '$*' was refused ($want)"
            fi
            ;;
        *) fail "install: '$*' gave another error (rc=$rc, got: $err)" ;;
    esac
}
expect_install_refusal "--scope needs a PATH" --print --scope
expect_install_refusal "--scope needs a PATH" --uninstall --scope
expect_install_refusal "--scope needs a PATH" --print --scope "$d/other" --scope
expect_install_refusal "--scope needs a PATH" --uninstall --scope "$d/other" --scope
expect_install_refusal "--exclude needs a GLOB" --print --scope "$d/other" --exclude
expect_install_refusal "--min needs a SIZE" --print --scope "$d/other" --min
# An empty value is no value either.
expect_install_refusal "--scope needs a PATH" --print --scope ""
expect_install_refusal "--scope needs a PATH" --uninstall --scope ""
expect_install_refusal "--scope needs a PATH" --uninstall --scope=
expect_install_refusal "--min needs a SIZE" --print --min ""
expect_install_refusal "--exclude needs a GLOB" --print --exclude ""
expect_install_refusal "--exclude needs a GLOB" --print --exclude=
# A successful install here would schedule a job that refuses to scan.
root_alias=/system/volumes/data
if [ ! -d "$root_alias" ]; then
    root_alias="$d/data-root"
    ln -s /System/Volumes/Data "$root_alias"
fi
for scope in / "$root_alias"; do
    expect_install_refusal "sweeps system/Apple areas" --print --scope "$scope"
    expect_install_refusal "sweeps system/Apple areas" --scope "$d/other" --scope "$scope"
done
mkdir -p "$d/home/Library/Caches/fclones-old"
rc=0
"$SCRIPT" --scope "$d/home/Library/Caches/fclones-old" >/dev/null 2>&1 || rc=$?
assert_eq "scope in cache: a directory that only starts with the cache's name is accepted" "$rc" "0"

echo
if [ "$FAILED" -eq 0 ]; then echo "all tests passed"; else echo "some tests FAILED"; fi
[ "$FAILED" -eq 0 ] || exit "$FAILED"
RUN_COMPLETE=1
exit 0
