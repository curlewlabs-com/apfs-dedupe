#!/bin/sh
# The compiled engine's apply subcommand without --apply: what it leaves
# alone and why, what it would clone, and the summary a scheduled run's log
# keeps.
#
# The plan is the promise an --apply run keeps, so these cases guard that it
# skips every file the apply must not touch, under the reason the summary
# gives, and counts what it would reclaim as the apply would. Each case
# requires the status and both streams it expects, written out in full. Cases
# that need a library from test/inject (a dataless file, a moving clock, a
# hook) set it up first.
#
# Run by test/test.sh: sh test/test_apply.sh ENGINE INJECT, the engine under
# test and the directory holding the built libraries.
set -eu

ENGINE=$1
INJECT=$2
WORK=$(mktemp -d /private/tmp/apfsdedupe-apply.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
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

IN="$WORK/in"
OUT="$WORK/out"
ERR="$WORK/err"

# report [FILE... [-- FILE...]...]: an fclones report on stdout, with the
# groups separated by --, and $STATS as the members of header.stats.
report() {
    printf '{"header":{"stats":{%s}},"groups":[{"files":[' "${STATS:-}"
    sep=''
    for f in "$@"; do
        if [ "$f" = -- ]; then
            printf ']},{"files":['
            sep=''
            continue
        fi
        printf '%s"%s"' "$sep" "$f"
        sep=','
    done
    printf ']}]}'
}

# engine ARGS...: the engine's apply on $IN, into $OUT and $ERR, status in RC.
engine() {
    RC=0
    "$ENGINE" apply "$@" <"$IN" >"$OUT" 2>"$ERR" || RC=$?
}

# planned LABEL ERRTEXT ARGS...: engine ARGS, which must exit 0 with ERRTEXT
# as the whole of stderr.
planned() {
    label=$1
    want_err=$2
    shift 2
    engine "$@"
    assert_eq "$label: status 0, and stderr as expected" "$RC|$(cat "$ERR")" "0|$want_err"
}

# expect FILE LABEL: FILE holds exactly the text on stdin.
expect() {
    if printf '%s\n' "$(cat)" | cmp -s - "$1"; then
        pass "$2"
    else
        fail "$2"
        printf '%s\n' "$(cat "$1")" | sed 's/^/    got: /'
    fi
}

# injected LIBS ARGS...: engine ARGS with the libraries LIBS (names in
# test/inject, separated by spaces) loaded, and $STATE as their state.
injected() {
    libs=''
    for lib in $1; do
        libs="$libs${libs:+:}$INJECT/$lib.dylib"
    done
    shift
    RC=0
    DYLD_INSERT_LIBRARIES="$libs" INJECT_STATE="$STATE" "$ENGINE" apply "$@" <"$IN" >"$OUT" \
        2>"$ERR" || RC=$?
}

# ---- options ----

printf '{"groups":[]}' >"$IN"
USAGE="usage: apfs-dedupe-engine apply [--apply --work-dir DIR] [--verbose]
                                [--shared FILE] [--scan-seconds N]
                                [--files-scanned N] < REPORT"
# An apply's summary says what it did, not what it would do; a reader of a
# nightly log must not take a plan for a run. test_apply_start.sh covers the
# checks an apply makes first, and test_apply_swap.sh what it does.
engine --apply --work-dir "$WORK/w"
assert_eq "options: --apply reports what it reclaimed, not a plan" \
    "$RC:$(cat "$ERR"):$(cat "$OUT")" "0::reclaimed: 0.0 B allocated (0.0 B logical) across 0 files"
for args in "--verb" "--verbose=1" "--shared" "--scan-seconds 1.5" "--scan-seconds" \
    "--files-scanned 1e3" "--files-scanned -5" "--scan-seconds +5" "--scan-seconds 9223372036854775808" "extra" "-v"; do
    # shellcheck disable=SC2086  # each case is split into its words on purpose
    engine $args
    assert_eq "options: '$args' is a usage error" "$RC:$(cat "$ERR")" "2:$USAGE"
done
engine --scan-seconds -9223372036854775808
assert_eq "options: the most negative --scan-seconds is taken" "$RC:$(head -n1 "$OUT")" \
    "0:scan completed in -9223372036854775808s"

# ---- stats and the summary's first lines ----

d="$WORK/stats"
mkdir "$d"
printf same >"$d/c"
printf same >"$d/d"
report "$d/c" "$d/d" >"$WORK/plain"
plan="would clone $d/c -> $d/d  (4.0 KiB allocated (4.0 B logical))"

STATS='"redundant_file_size":1536,"redundant_file_count":7' report "$d/c" "$d/d" >"$IN"
planned "stats: size and count" "checking 2 files in 1 groups..."
expect "$OUT" "stats: the found line gives fclones' size and count, each from its own member" <<EOF
$plan
duplicates found by fclones: 1.5 KiB logical in 7 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
STATS='"redundant_file_size":0,"redundant_file_count":0' report "$d/c" "$d/d" >"$IN"
planned "stats: explicit zeros" "checking 2 files in 1 groups..."
expect "$OUT" "stats: an explicit zero size and count are printed, not taken as absent" <<EOF
$plan
duplicates found by fclones: 0.0 B logical in 0 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
STATS='"redundant_file_size":1048576' report "$d/c" "$d/d" >"$IN"
planned "stats: no count" "checking 2 files in 1 groups..."
expect "$OUT" "stats: a missing count is a question mark" <<EOF
$plan
duplicates found by fclones: 1.0 MiB logical in ? files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
for stats in '"redundant_file_count":0' '"redundant_file_count":3' ''; do
    STATS=$stats report "$d/c" "$d/d" >"$IN"
    planned "stats: {$stats}" "checking 2 files in 1 groups..."
    expect "$OUT" "stats: without a size {$stats}, there is no found line" <<EOF
$plan
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
done

cp "$WORK/plain" "$IN"
printf '{"withheld":3,"groups":[]}' >"$WORK/shared"
planned "scan line: files and seconds" "checking 2 files in 1 groups..." --scan-seconds 59 --files-scanned 10 --shared "$WORK/shared"
expect "$OUT" "scan line: the files scanned include the prefilter's withheld files" <<EOF
$plan
scanned: 13 files in 59s
not re-hashed: 3 files already sharing storage with an identical file
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
for case in "60:1m00s" "3599:59m59s" "3600:1h00m" "-5:-5s" "0:0s"; do
    planned "scan line: ${case%%:*} seconds" "checking 2 files in 1 groups..." --scan-seconds "${case%%:*}"
    expect "$OUT" "scan line: ${case%%:*} seconds read as ${case#*:}" <<EOF
$plan
scan completed in ${case#*:}
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
done
printf '{"withheld":9223372036854775807,"groups":[]}' >"$WORK/shared"
engine --scan-seconds 1 --files-scanned 9223372036854775807 --shared "$WORK/shared"
assert_eq "scan line: the largest file count and withheld count add up" "$RC|$(sed -n 2p "$OUT")" \
    "0|scanned: 18446744073709551614 files in 1s"

# ---- what is left alone, and why ----

# One group holds a duplicate for each check that leaves one alone, in the
# order the checks run, so each reason is counted once and the verbose line
# names the check that made it. The unreadable directory has a mode of 000.
d="$WORK/skips"
mkdir "$d" "$d/locked-dir" "$d/elsewhere"
printf same >"$d/c"
printf same >"$d/plain"
ln -s c "$d/link"
printf same >"$d/linked"
ln "$d/linked" "$d/elsewhere/linked"
ln "$d/c" "$d/c-again"
cp -c "$d/c" "$d/clone"
printf same >"$d/uchg"
chflags uchg "$d/uchg"
printf same >"$d/deny"
chmod +a "everyone allow read" "$d/deny"
chmod +a# 1 "everyone deny delete" "$d/deny"
printf same >"$d/locked-dir/f"
chmod 000 "$d/locked-dir"
printf same >"$d/file"
ln -s loop "$d/loop"
report "$d/c" "$d/missing" "$d/link" "$d/linked" "$d/c-again" "$d/clone" "$d/uchg" "$d/deny" \
    "$d/locked-dir/f" "$d/file/x" "$d/loop/x" "$d/plain" >"$IN"
engine --verbose
assert_eq "skips: one of each, verbose: status 0" "$RC" 0
expect "$OUT" "skips: only the plain duplicate is planned; the clone counts as saved" <<EOF
would clone $d/c -> $d/plain  (4.0 KiB allocated (4.0 B logical))
already saved by earlier clones: 4.0 KiB allocated (4.0 B logical) across 1 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
skipped: 7 files
  1  unreadable (privacy protection or permissions)
  1  reached through a symlinked path component
  1  hard-linked elsewhere (a clone would break the link)
  2  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
  2  could not be examined
  to include privacy-protected folders (Desktop, Documents, Downloads, ...), run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run cannot reach them
EOF
expect "$ERR" "skips: each verbose line names the file and the check" <<EOF
checking 12 files in 1 groups...
skip $d/missing: No such file or directory
skip $d/linked: hard-linked (2 links); cloning would break the link and reclaim nothing
skip $d/uchg: immutable or undeletable; skipped without cloning
skip $d/deny: an ACL entry denies deleting it; skipped without cloning
skip $d/locked-dir/f: Permission denied
skip $d/file/x: Not a directory
skip $d/loop/x: Too many levels of symbolic links
EOF
planned "skips: one of each, summary only" "checking 12 files in 1 groups..."
expect "$OUT" "skips: without --verbose, no per-file line and the hint to re-run" <<EOF
would clone $d/c -> $d/plain  (4.0 KiB allocated (4.0 B logical))
already saved by earlier clones: 4.0 KiB allocated (4.0 B logical) across 1 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
skipped: 7 files
  1  unreadable (privacy protection or permissions)
  1  reached through a symlinked path component
  1  hard-linked elsewhere (a clone would break the link)
  2  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
  2  could not be examined
  to include privacy-protected folders (Desktop, Documents, Downloads, ...), run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run cannot reach them
  re-run with --verbose to list every skipped file
EOF

# The groups end at their canonical: missing (counted), a directory (not
# counted), immutable (each duplicate counted as protected, naming it).
mkdir "$d/dir"
printf same >"$d/locked-canonical"
chflags uchg "$d/locked-canonical"
report "$d/gone" "$d/plain" -- "$d/dir" "$d/plain" -- "$d/locked-canonical" "$d/plain" "$d/file" \
    >"$IN"
engine --verbose
assert_eq "canonical: missing, a directory, immutable: status 0" "$RC" 0
expect "$OUT" "canonical: the plan clones nothing, and counts what it left" <<EOF
would reclaim: 0.0 B allocated (0.0 B logical) across 0 files
skipped: 3 files
  2  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
  1  could not be examined
EOF
expect "$ERR" "canonical: a missing one ends its group; an immutable one protects each duplicate" <<EOF
checking 7 files in 3 groups...
skip $d/gone: cannot stat (skipping group): No such file or directory
skip $d/plain: its canonical $d/locked-canonical is immutable or undeletable; skipped without cloning
skip $d/file: its canonical $d/locked-canonical is immutable or undeletable; skipped without cloning
EOF

# A sparse duplicate frees no blocks, which the plan says before its size.
d="$WORK/sparse"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/c"
dd if=/dev/zero of="$d/d" bs=1 count=0 seek=1048576 2>/dev/null
report "$d/c" "$d/d" >"$IN"
planned "sparse" "checking 2 files in 1 groups..."
expect "$OUT" "sparse: allocated bytes lead, logical bytes follow" <<EOF
would clone $d/c -> $d/d  (0.0 B allocated (1.0 MiB logical))
would reclaim: 0.0 B allocated (1.0 MiB logical) across 1 files
EOF

# ---- names ----

# fclones escapes a newline, a tab and a backslash in a name; the plan shows
# each escaped, so a name cannot add a line to the plan.
d="$WORK/names"
mkdir "$d"
printf same >"$d/c"
printf same >"$d/$(printf 'new\nline\\back\ttab')"
printf '{"groups":[{"files":["%s/c","%s/new\\\\nline\\\\\\\\back\\\\ttab"]}]}' "$d" "$d" >"$IN"
planned "names: escaped" "checking 2 files in 1 groups..."
expect "$OUT" "names: a control character or backslash is shown escaped" <<EOF
would clone $d/c -> $d/new\\nline\\\\back\\ttab  (4.0 KiB allocated (4.0 B logical))
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
# Past those, a name is written as it is where it is well-formed text above
# U+009F, and each byte escaped where it is DEL, a C1 control a terminal can
# take as a command, a bidirectional override that reorders how the line is
# shown or a directional mark that changes the order of what is around it, a
# line separator a viewer can break the line at, or not UTF-8. The
# duplicates do not exist, so each is named in a skip line.
# fclones writes each such byte as \xNN, with the backslash escaped for JSON.
report "$d/c" "$d/del\\\\x7fx" "$d/c1\\\\xc2\\\\x9bx" "$d/rl\\\\xe2\\\\x80\\\\xaex" "$d/ls\\\\xe2\\\\x80\\\\xa8x" \
    "$d/bad\\\\xffx" "$d/nb\\\\xc2\\\\xa0x" "$d/zw\\\\xe2\\\\x80\\\\x8bx" "$d/e\\\\xc3\\\\xa9x" \
    "$d/alm\\\\xd8\\\\x9cx" "$d/lrm\\\\xe2\\\\x80\\\\x8ex" "$d/rlm\\\\xe2\\\\x80\\\\x8fx" >"$IN"
engine --verbose
expect "$ERR" "names: what could forge a line or drive a terminal is escaped by the byte" <<EOF
checking 12 files in 1 groups...
skip $d/del\\x7fx: No such file or directory
skip $d/c1\\xc2\\x9bx: No such file or directory
skip $d/rl\\xe2\\x80\\xaex: No such file or directory
skip $d/ls\\xe2\\x80\\xa8x: No such file or directory
skip $d/bad\\xffx: No such file or directory
skip $d/nb$(printf '\302\240')x: No such file or directory
skip $d/zw$(printf '\342\200\213')x: No such file or directory
skip $d/e$(printf '\303\251')x: No such file or directory
skip $d/alm\\xd8\\x9cx: No such file or directory
skip $d/lrm\\xe2\\x80\\x8ex: No such file or directory
skip $d/rlm\\xe2\\x80\\x8fx: No such file or directory
EOF

# ---- the prefilter's withheld sets ----

d="$WORK/shared-sets"
mkdir "$d"
for f in a b x y p q; do printf '%s' "$f$f" >"$d/$f"; done
report "$d/a" "$d/b" >"$IN"
printf '{"withheld":3,"groups":[{"file_len":2,"files":["%s/b","%s/x"]},{"file_len":2,"files":["%s/p","%s/q","%s/y"]}]}' \
    "$d" "$d" "$d" "$d" "$d" >"$WORK/shared"
planned "shared: merged" "checking 6 files in 2 groups..." --shared "$WORK/shared"
expect "$OUT" "shared: a set joins the group holding its first file, and the rest follow" <<EOF
would clone $d/a -> $d/b  (4.0 KiB allocated (2.0 B logical))
would clone $d/a -> $d/x  (4.0 KiB allocated (2.0 B logical))
would clone $d/p -> $d/q  (4.0 KiB allocated (2.0 B logical))
would clone $d/p -> $d/y  (4.0 KiB allocated (2.0 B logical))
not re-hashed: 3 files already sharing storage with an identical file
would reclaim: 16.0 KiB allocated (8.0 B logical) across 4 files
EOF

# ---- inspection order ----

# Three groups of 323 files in all, with a symlink and a missing path
# among them: the plan has each group's duplicates in report order. The
# symlink is passed over without a skip.
d="$WORK/many"
mkdir "$d"
set --
for g in 1 2 3; do
    [ "$g" = 1 ] || set -- "$@" --
    case $g in 1) n=100 ;; 2) n=150 ;; *) n=73 ;; esac
    i=0
    while [ "$i" -lt "$n" ]; do
        printf 'group %s' "$g" >"$d/g$g-$i"
        set -- "$@" "$d/g$g-$i"
        i=$((i + 1))
    done
done
rm "$d/g2-7"
ln -s g2-0 "$d/g2-7"
rm "$d/g3-40"
report "$@" >"$IN"
planned "order: 323 files in three groups" "checking 323 files in 3 groups...
skip $d/g3-40: No such file or directory" --verbose
for g in 1 2 3; do
    case $g in 1) n=100 ;; 2) n=150 ;; *) n=73 ;; esac
    i=1
    while [ "$i" -lt "$n" ]; do
        case $g-$i in
            2-7 | 3-40) ;;
            *) echo "would clone $d/g$g-0 -> $d/g$g-$i  (4.0 KiB allocated (7.0 B logical))" ;;
        esac
        i=$((i + 1))
    done
done >"$WORK/order.want"
cat >>"$WORK/order.want" <<EOF
would reclaim: 1.2 MiB allocated (2.2 KiB logical) across 318 files
skipped: 1 files
  1  could not be examined
EOF
if cmp -s "$WORK/order.want" "$OUT"; then
    pass "order: every duplicate but the symlink and the missing one is planned, in report order"
else
    fail "order: the plan is not every duplicate in report order"
    diff "$WORK/order.want" "$OUT" || true
fi
STATE="$WORK/state"
mkdir "$STATE"

printf '{"groups":[]}' >"$IN"
engine
assert_eq "empty report: no checking line, and a zero plan" "$RC|$(cat "$ERR")|$(cat "$OUT")" \
    "0||would reclaim: 0.0 B allocated (0.0 B logical) across 0 files"
printf '{"groups":[{"files":["%s"]},{"files":[]}]}' "$WORK/stats/c" >"$IN"
engine
assert_eq "groups of one: nothing to check" "$RC|$(cat "$ERR")|$(cat "$OUT")" \
    "0||would reclaim: 0.0 B allocated (0.0 B logical) across 0 files"

# ---- dataless files ----

# Only a signed-in cloud account makes a real one, so the files library sets
# the flag on the lstat of the files named in its dataless file.
d="$WORK/dataless"
mkdir "$d"
for f in c d e; do printf same >"$d/$f"; done
printf '%s\n' "$d/d" >"$STATE/dataless"
report "$d/c" "$d/d" "$d/e" -- "$d/d" "$d/c" >"$IN"
injected files --verbose
expect "$ERR" "dataless: a duplicate is skipped, and a canonical ends its group" <<EOF
checking 5 files in 2 groups...
skip $d/d: dataless (cloud-evicted); skipped to avoid forcing a download
skip $d/d: dataless (cloud-evicted); skipping group to avoid forcing a download
EOF
assert_eq "dataless: both are counted, and only the other duplicate is planned" \
    "$RC|$(grep -c '^would clone' "$OUT")|$(grep cloud-evicted "$OUT")" \
    "0|1|  2  cloud-evicted (a clone would re-download them)"
rm "$STATE/dataless"

# A compressed file holds its bytes on the disk, so only the dataless flag
# means a clone would download it: a compressed duplicate is planned, and one
# that is compressed and dataless is not.
printf '%s\n' "$d/d" >"$STATE/compressed"
report "$d/c" "$d/d" >"$IN"
injected files
assert_eq "dataless: a compressed duplicate is planned" "$RC|$(cat "$ERR")|$(cat "$OUT")" \
    "0|checking 2 files in 1 groups...|would clone $d/c -> $d/d  (4.0 KiB allocated (4.0 B logical))
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files"
printf '%s\n' "$d/d" >"$STATE/dataless"
injected files
assert_eq "dataless: a compressed and dataless duplicate is skipped" "$RC|$(cat "$OUT")" \
    "0|would reclaim: 0.0 B allocated (0.0 B logical) across 0 files
skipped: 1 files
  1  cloud-evicted (a clone would re-download them)
  re-run with --verbose to list every skipped file"
rm "$STATE/dataless" "$STATE/compressed"

# No clone is made from a compressed canonical (dedupe.c says why), and a dry
# run plans as an apply does: the duplicate is a skip, named and counted.
printf '%s\n' "$d/c" >"$STATE/compressed"
report "$d/c" "$d/d" >"$IN"
injected files --verbose
assert_eq "compressed: a dry run plans no clone from a compressed canonical, and counts its duplicate" \
    "$RC|$(cat "$ERR")|$(cat "$OUT")" \
    "0|checking 2 files in 1 groups...
skip $d/d: its canonical is compressed; skipped without cloning|would reclaim: 0.0 B allocated (0.0 B logical) across 0 files
skipped: 1 files
  1  their canonical is compressed (a clone of it would be made again on every run, and one given a plain file's flags would read as empty)"
rm "$STATE/compressed"

# ---- an ACL that cannot be read ----

# A deny of readsecurity to the owner fails lstat as well as the ACL read, so
# the hook adds it just after the inspection's lstat: the inspection stands,
# and the ACL read the protection check makes fails. A failure is not taken
# as no ACL: the duplicate is skipped under its errno.
d="$WORK/acl-unreadable"
mkdir "$d"
printf same >"$d/c"
printf same >"$d/d"
report "$d/c" "$d/d" >"$IN"
printf 'lstat\n' >"$STATE/hook-on"
cat >"$STATE/hook" <<EOF
[ "\$1:\$4" = "after:$d/d" ] || exit 0
chmod +a "user:\$(id -un) deny readsecurity" "$d/d"
EOF
injected files --verbose
chmod -N "$d/d"
assert_eq "ACL: one that cannot be read skips the duplicate, with the read's error" \
    "$RC|$(sed -n 2p "$ERR")|$(grep -c '^would clone' "$OUT")|$(grep 'unreadable (' "$OUT")" \
    "0|skip $d/d: cannot read its ACL: Permission denied|0|  1  unreadable (privacy protection or permissions)"
rm "$STATE/hook-on" "$STATE/hook"

# ---- progress ----

# The clock is moved by a hook just before a group's first lstat, and read
# once per group after it is planned: a group finished just short of a minute
# writes nothing, and one at a minute writes the line. The next minute is
# counted from the last line, not from the start: d's line comes late, at
# 150 s, and e, at 200 s, is past the next minute counted from the start
# (180 s) and short of the one counted from that line (210 s), so it writes
# nothing.
d="$WORK/progress"
mkdir "$d"
for f in a1 a2 b1 b2 c1 c2 d1 d2 e1 e2 f1 f2; do printf same >"$d/$f"; done
report "$d/a1" "$d/gone" -- "$d/b1" "$d/b2" -- "$d/c1" "$d/c2" -- "$d/d1" "$d/d2" -- "$d/e1" "$d/e2" \
    -- "$d/f1" "$d/f2" >"$IN"
printf 'lstat\n' >"$STATE/hook-on"
cat >"$STATE/hook" <<EOF
[ "\$1" = before ] || exit 0
case \$4 in
    $d/b1) echo 59999999999 >"\$INJECT_STATE/clock" ;;
    $d/c1) echo 60000000000 >"\$INJECT_STATE/clock" ;;
    $d/d1) echo 150000000000 >"\$INJECT_STATE/clock" ;;
    $d/e1) echo 200000000000 >"\$INJECT_STATE/clock" ;;
    $d/f1) echo 3785000000000 >"\$INJECT_STATE/clock" ;;
esac
EOF
injected "files clock"
assert_eq "progress: status 0" "$RC" 0
expect "$ERR" "progress: a line once a minute has passed, without a clone count in a dry-run" <<EOF
checking 12 files in 6 groups...
progress: 6 of 12 files checked (50%), 1 skipped, 1m00s elapsed
progress: 8 of 12 files checked (66%), 1 skipped, 2m30s elapsed
progress: 12 of 12 files checked (100%), 1 skipped, 1h03m elapsed
EOF
rm "$STATE/hook-on" "$STATE/hook" "$STATE/clock"

# ---- failures that end the run ----

printf '{"groups":' >"$IN"
engine
assert_eq "report: a malformed report is refused in one line, before any check" \
    "$RC:$(cat "$ERR"):$(cat "$OUT")" \
    "1:error: could not parse fclones JSON report: unexpected end of input at byte 10:"
cp "$WORK/plain" "$IN"
# Standard output is open for reading only, so every write fails, rather
# than closed, where the first descriptor the runtime opened would take it.
RC=0
"$ENGINE" apply <"$IN" 1<"$IN" 2>"$ERR" || RC=$?
assert_eq "output: a plan that cannot be written is an error, not a quiet success" \
    "$RC:$(tail -n1 "$ERR")" \
    "1:error: could not write the plan to standard output"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
