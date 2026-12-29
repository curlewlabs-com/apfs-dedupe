#!/bin/sh
# The compiled engine's apply subcommand, which so far only plans: what it
# leaves alone and why, what it would clone, and the summary a scheduled
# run's log keeps.
#
# The plan is the promise an --apply run keeps, so these cases guard that it
# skips every file the apply must not touch, under the reason the summary
# gives, and counts what it would reclaim as the apply would. Each case
# without an injection library also runs lib/apply.py on the same input and
# requires the same status, stdout and stderr byte for byte; the expected
# text is written out as well, so the cases keep their meaning when the
# Python is gone. Cases that need a library from test/inject (a dataless
# file, another Mac's sysctls, a moving clock) run the engine alone.
#
# Run by test/test.sh: sh test/test_apply.sh ENGINE PYTHON_ENGINE INJECT,
# the engine under test, lib/apply.py beside it, and the directory holding
# the built libraries.
set -eu

ENGINE=$1
PYENGINE=$2
INJECT=$3
WORK=$(mktemp -d /private/tmp/apfsdedupe-apply.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    chflags -R nouchg "$WORK" 2>/dev/null || true
    chmod -R -N "$WORK" 2>/dev/null || true
    chmod -R u+rwx "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

FAILED=0
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
    printf 'FAIL: %s\n' "$1"
    FAILED=1
}
assert_eq() { # assert_eq LABEL ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

# The worker count lib/apply.py chooses on this Mac, as its checking line gives it.
levels=$(sysctl -n hw.nperflevels 2>/dev/null || echo 0)
workers=1
if [ "$levels" -ge 2 ]; then
    workers=$(sysctl -n "hw.perflevel$((levels - 1)).logicalcpu" 2>/dev/null || echo 1)
    [ "$workers" -ge 1 ] || workers=1
fi
if [ "$workers" = 1 ]; then THREADS="1 thread"; else THREADS="$workers threads"; fi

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

# both LABEL ARGS...: engine ARGS, and lib/apply.py ARGS on the same input,
# which must agree byte for byte.
both() {
    label=$1
    shift
    engine "$@"
    py_rc=0
    python3 -B "$PYENGINE" "$@" <"$IN" >"$WORK/py.out" 2>"$WORK/py.err" || py_rc=$?
    if [ "$RC" = "$py_rc" ] && cmp -s "$OUT" "$WORK/py.out" && cmp -s "$ERR" "$WORK/py.err"; then
        pass "$label: the same as lib/apply.py"
    else
        fail "$label: differs from lib/apply.py (status $RC against $py_rc)"
        diff "$WORK/py.out" "$OUT" || true
        diff "$WORK/py.err" "$ERR" || true
    fi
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
USAGE="usage: apfs-dedupe-engine apply [--verbose] [--shared FILE] [--scan-seconds N]
                                [--files-scanned N] < REPORT"
# Replacing files is lib/apply.py's until the engine's own apply exists; a
# caller that asks for it must not get a plan and a status of 0 instead.
engine --apply --work-dir "$WORK/w"
assert_eq "options: --apply is refused, and nothing is read or written" "$RC:$(cat "$ERR"):$(cat "$OUT")" \
    "2:error: this engine's apply only plans so far; --apply is not available in it yet.:"
for args in "--verb" "--verbose=1" "--shared" "--scan-seconds 1.5" "--scan-seconds" \
    "--files-scanned 1e3" "--scan-seconds +5" "--scan-seconds 9223372036854775808" "extra" "-v"; do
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
both "stats: size and count"
expect "$OUT" "stats: the found line gives fclones' size and count, each from its own member" <<EOF
$plan
duplicates found by fclones: 1.5 KiB logical in 7 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
STATS='"redundant_file_size":0,"redundant_file_count":0' report "$d/c" "$d/d" >"$IN"
both "stats: explicit zeros"
expect "$OUT" "stats: an explicit zero size and count are printed, not taken as absent" <<EOF
$plan
duplicates found by fclones: 0.0 B logical in 0 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
STATS='"redundant_file_size":1048576' report "$d/c" "$d/d" >"$IN"
both "stats: no count"
expect "$OUT" "stats: a missing count is a question mark" <<EOF
$plan
duplicates found by fclones: 1.0 MiB logical in ? files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
for stats in '"redundant_file_count":0' '"redundant_file_count":3' ''; do
    STATS=$stats report "$d/c" "$d/d" >"$IN"
    both "stats: {$stats}"
    expect "$OUT" "stats: without a size {$stats}, there is no found line" <<EOF
$plan
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
done

cp "$WORK/plain" "$IN"
printf '{"withheld":3,"groups":[]}' >"$WORK/shared"
both "scan line: files and seconds" --scan-seconds 59 --files-scanned 10 --shared "$WORK/shared"
expect "$OUT" "scan line: the files scanned include the prefilter's withheld files" <<EOF
$plan
scanned: 13 files in 59s
not re-hashed: 3 files already sharing storage with an identical file
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF
for case in "60:1m00s" "3599:59m59s" "3600:1h00m" "-5:-5s" "0:0s"; do
    both "scan line: ${case%%:*} seconds" --scan-seconds "${case%%:*}"
    assert_eq "scan line: ${case%%:*} seconds read as ${case#*:}" "$(sed -n 2p "$OUT")" \
        "scan completed in ${case#*:}"
done
printf '{"withheld":18446744073709551615,"groups":[]}' >"$WORK/shared"
engine --scan-seconds 1 --files-scanned 9223372036854775807 --shared "$WORK/shared"
assert_eq "scan line: a sum past 64 bits is written whole" "$(sed -n 2p "$OUT")" \
    "scanned: 27670116110564327422 files in 1s"
engine --scan-seconds 1 --files-scanned -5 --shared "$WORK/shared"
assert_eq "scan line: a negative file count is added as a number" "$(sed -n 2p "$OUT")" \
    "scanned: 18446744073709551610 files in 1s"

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
both "skips: one of each, verbose" --verbose
expect "$OUT" "skips: only the plain duplicate is planned; the clone counts as saved" <<EOF
would clone $d/c -> $d/plain  (4.0 KiB allocated (4.0 B logical))
already saved by earlier clones: 4.0 KiB allocated (4.0 B logical) across 1 files
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
skipped: 7 files
  1  unreadable (privacy protection or permissions)
  1  reached through a symlinked path component
  1  hard-linked elsewhere (a clone would break the link)
  2  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical (left as they are)
  2  could not be examined
  to include privacy-protected folders (Desktop, Documents, Downloads, ...), run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run cannot reach them
EOF
expect "$ERR" "skips: each verbose line names the file and the check" <<EOF
checking 12 files in 1 groups on $THREADS...
skip $d/missing: [Errno 2] No such file or directory: '$d/missing'
skip $d/linked: hard-linked (2 links); cloning would break the link and reclaim nothing
skip $d/uchg: immutable or undeletable; skipped without cloning
skip $d/deny: an ACL entry denies deleting it; skipped without cloning
skip $d/locked-dir/f: [Errno 13] Permission denied: '$d/locked-dir/f'
skip $d/file/x: [Errno 20] Not a directory: '$d/file/x'
skip $d/loop/x: [Errno 62] Too many levels of symbolic links: '$d/loop/x'
EOF
both "skips: one of each, summary only"
assert_eq "skips: without --verbose, no per-file line and the hint to re-run" \
    "$(cat "$ERR")|$(tail -n1 "$OUT")" \
    "$(head -n1 "$WORK/py.err")|  re-run with --verbose to list every skipped file"

# The groups end at their canonical: missing (counted), a directory (not
# counted), immutable (each duplicate counted as protected, naming it).
mkdir "$d/dir"
printf same >"$d/locked-canonical"
chflags uchg "$d/locked-canonical"
report "$d/gone" "$d/plain" -- "$d/dir" "$d/plain" -- "$d/locked-canonical" "$d/plain" "$d/file" \
    >"$IN"
both "canonical: missing, a directory, immutable" --verbose
expect "$ERR" "canonical: a missing one ends its group; an immutable one protects each duplicate" <<EOF
checking 7 files in 3 groups on $THREADS...
skip $d/gone: cannot stat (skipping group): [Errno 2] No such file or directory: '$d/gone'
skip $d/plain: its canonical $d/locked-canonical is immutable or undeletable; skipped without cloning
skip $d/file: its canonical $d/locked-canonical is immutable or undeletable; skipped without cloning
EOF

# A sparse duplicate frees no blocks, which the plan says before its size.
d="$WORK/sparse"
mkdir "$d"
head -c 1048576 /dev/urandom >"$d/c"
dd if=/dev/zero of="$d/d" bs=1 count=0 seek=1048576 2>/dev/null
report "$d/c" "$d/d" >"$IN"
both "sparse"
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
both "names: escaped"
expect "$OUT" "names: a control character or backslash is shown escaped" <<EOF
would clone $d/c -> $d/new\\nline\\\\back\\ttab  (4.0 KiB allocated (4.0 B logical))
would reclaim: 4.0 KiB allocated (4.0 B logical) across 1 files
EOF

# ---- the prefilter's withheld sets ----

d="$WORK/shared-sets"
mkdir "$d"
for f in a b x y p q; do printf '%s' "$f$f" >"$d/$f"; done
report "$d/a" "$d/b" >"$IN"
printf '{"withheld":3,"groups":[{"file_len":2,"files":["%s/b","%s/x"]},{"file_len":2,"files":["%s/p","%s/q","%s/y"]}]}' \
    "$d" "$d" "$d" "$d" "$d" >"$WORK/shared"
both "shared: merged" --shared "$WORK/shared"
expect "$OUT" "shared: a set joins the group holding its first file, and the rest follow" <<EOF
would clone $d/a -> $d/b  (4.0 KiB allocated (2.0 B logical))
would clone $d/a -> $d/x  (4.0 KiB allocated (2.0 B logical))
would clone $d/p -> $d/q  (4.0 KiB allocated (2.0 B logical))
would clone $d/p -> $d/y  (4.0 KiB allocated (2.0 B logical))
not re-hashed: 3 files already sharing storage with an identical file
would reclaim: 16.0 KiB allocated (8.0 B logical) across 4 files
EOF

# ---- inspection order and the worker count (I9-I13, I16, I18, I20) ----

# Three groups over 64 x 5 + 3 files, so the files cross every multiple of
# the chunk lib/apply.py's threads took, with a symlink and a missing path
# among them: the plan is lib/apply.py's, whichever count of threads that
# used, and the same with one worker as with three.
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
both "order: 323 files across chunks" --verbose
assert_eq "order: every duplicate but the symlink and the missing one is planned" \
    "$(grep -c '^would clone ' "$OUT")|$(tail -n3 "$OUT")" \
    "318|would reclaim: 1.2 MiB allocated (2.2 KiB logical) across 318 files
skipped: 1 files
  1  could not be examined"
STATE="$WORK/state"
mkdir "$STATE"
printf 'hw.nperflevels=2\nhw.perflevel1.logicalcpu=1\n' >"$STATE/sysctl"
cp "$OUT" "$WORK/plan-before"
injected sysctl --verbose
cp "$OUT" "$WORK/plan-one"
sed 1d "$ERR" >"$WORK/err-one"
printf 'hw.nperflevels=2\nhw.perflevel1.logicalcpu=3\n' >"$STATE/sysctl"
injected sysctl --verbose
assert_eq "order: one worker and three give the same plan" \
    "$(cmp -s "$WORK/plan-one" "$OUT" && cmp -s "$WORK/plan-before" "$OUT" && sed 1d "$ERR" | cmp -s - "$WORK/err-one" && echo same)" \
    "same"
assert_eq "order: the checking line names the worker count" "$(head -n1 "$ERR")" \
    "checking 323 files in 3 groups on 3 threads..."

# I1-I5: lib/apply.py's worker count, from the sysctls of other Macs.
cp "$WORK/plain" "$IN"
for case in "hw.nperflevels=|1 thread" "hw.nperflevels=1|1 thread" \
    "hw.nperflevels=2 hw.perflevel1.logicalcpu=4|4 threads" \
    "hw.nperflevels=3 hw.perflevel2.logicalcpu=2 hw.perflevel1.logicalcpu=6|2 threads" \
    "hw.nperflevels=2 hw.perflevel1.logicalcpu=|1 thread" \
    "hw.nperflevels=2 hw.perflevel1.logicalcpu=0|1 thread" \
    "hw.nperflevels=0|1 thread"; do
    # shellcheck disable=SC2086  # one sysctl line for each word
    printf '%s\n' ${case%%|*} >"$STATE/sysctl"
    injected sysctl
    assert_eq "workers: ${case%%|*} gives ${case#*|}" "$(cat "$ERR")" \
        "checking 2 files in 1 groups on ${case#*|}..."
done
rm "$STATE/sysctl"

printf '{"groups":[]}' >"$IN"
both "empty report"
assert_eq "empty report: no checking line, and a zero plan" "$(cat "$ERR")|$(cat "$OUT")" \
    "|would reclaim: 0.0 B allocated (0.0 B logical) across 0 files"
printf '{"groups":[{"files":["%s"]},{"files":[]}]}' "$WORK/stats/c" >"$IN"
both "groups of one"
assert_eq "groups of one: nothing to check" "$(cat "$ERR")" ""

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
checking 5 files in 2 groups on $THREADS...
skip $d/d: dataless (cloud-evicted); skipped to avoid forcing a download
skip $d/d: dataless (cloud-evicted); skipping group to avoid forcing a download
EOF
assert_eq "dataless: both are counted, and only the other duplicate is planned" \
    "$(grep -c '^would clone' "$OUT")|$(grep cloud-evicted "$OUT")" \
    "1|  2  cloud-evicted (a clone would re-download them)"
rm "$STATE/dataless"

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
    "$(sed -n 2p "$ERR")|$(grep -c '^would clone' "$OUT")|$(grep 'unreadable (' "$OUT")" \
    "skip $d/d: cannot read its ACL: [Errno 13] Permission denied|0|  1  unreadable (privacy protection or permissions)"
rm "$STATE/hook-on" "$STATE/hook"

# ---- progress (I36, I37) ----

# The clock is moved by a hook just before a group's first lstat, and read
# once per group after it is planned: a group finished just short of a minute
# writes nothing, one at a minute writes the line, and the next minute is
# counted from that line, not from the start.
d="$WORK/progress"
mkdir "$d"
for f in a1 a2 b1 b2 c1 c2 d1 d2 e1 e2; do printf same >"$d/$f"; done
report "$d/a1" "$d/gone" -- "$d/b1" "$d/b2" -- "$d/c1" "$d/c2" -- "$d/d1" "$d/d2" -- "$d/e1" "$d/e2" \
    >"$IN"
printf 'lstat\n' >"$STATE/hook-on"
cat >"$STATE/hook" <<EOF
[ "\$1" = before ] || exit 0
case \$4 in
    $d/b1) echo 59999999999 >"\$INJECT_STATE/clock" ;;
    $d/c1) echo 60000000000 >"\$INJECT_STATE/clock" ;;
    $d/d1) echo 119999999999 >"\$INJECT_STATE/clock" ;;
    $d/e1) echo 3785000000000 >"\$INJECT_STATE/clock" ;;
esac
EOF
injected "files clock"
expect "$ERR" "progress: a line once a minute has passed, without a clone count in a dry-run" <<EOF
checking 10 files in 5 groups on $THREADS...
progress: 6 of 10 files checked (60%), 1 skipped, 1m00s elapsed
progress: 10 of 10 files checked (100%), 1 skipped, 1h03m elapsed
EOF
rm "$STATE/hook-on" "$STATE/hook" "$STATE/clock"

# ---- failures that end the run ----

printf '{"groups":' >"$IN"
engine
assert_eq "report: a malformed report is refused in one line, before any check" \
    "$RC:$(cat "$ERR"):$(cat "$OUT")" \
    "1:error: could not parse fclones JSON report: unexpected end of input at byte 10:"
cp "$WORK/plain" "$IN"
RC=0
"$ENGINE" apply <"$IN" >&- 2>"$ERR" || RC=$?
assert_eq "output: a plan that cannot be written is an error, not a quiet success" \
    "$RC:$(tail -n1 "$ERR")" \
    "1:error: could not write the plan to standard output: [Errno 9] Bad file descriptor"

[ "$FAILED" -eq 0 ]
