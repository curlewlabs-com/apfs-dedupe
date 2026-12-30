#!/bin/sh
# The compiled engine's apply against lib/apply.py's, on trees they really
# change. Each case builds two identical trees, applies lib/apply.py to one
# and the engine to the other, and requires the same status, stdout and
# stderr, once each tree's own path is written as one name, and the same
# trees after: every file's bytes, which files share all their storage, mode,
# owner, flags, times, extended attributes and ACL, and what is left in each
# work directory (test/helpers/snapshot.c).
#
# A swap displaces a user's file, and the engine replaces lib/apply.py as the
# code that makes it, so every case here that needs no injection is a place
# the two could part on what a user's tree holds afterwards: a clone that
# lost its metadata, a file left as it was where the other replaced it, or a
# work directory left holding a file. test_apply_swap.sh covers the cases
# that need an injection library.
#
# Three differences are allowed and written out of both before the compare:
# the inspection line names lib/apply.py's thread count, the engine having no
# thread pool; the probe's work-file names are random; and the count of
# processes a run without root could not read changes between two runs.
#
# Run by test/test.sh: sh test/test_apply_paired.sh ENGINE PYTHON_ENGINE
# BUILT, the engine under test, lib/apply.py beside it, and the directory
# holding the built test helpers.
set -eu

ENGINE=$1
PYENGINE=$2
BUILT=$3
WORK=$(mktemp -d /private/tmp/apfsdedupe-paired.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    chflags -R nouchg,nouappnd "$WORK" 2>/dev/null || true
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

# Contents the trees' files are made from, the same for both trees.
head -c 1200000 /dev/urandom >"$WORK/big"
head -c 5000 /dev/urandom >"$WORK/small"

# stamp FILE [MODE]: FILE's modification and creation times, fixed so the two
# trees get the same, and MODE if given. A file the swap copies metadata from
# gets times unlike any other's, so a clone that kept the canonical's shows.
# A modification time set earlier than the creation time moves the creation
# time back to it, so the earlier time, set first, becomes the creation time.
STAMP=0
stamp() {
    STAMP=$((STAMP + 1))
    touch -t "2023010$((1 + STAMP % 9))0405.$((10 + STAMP % 50))" "$1"
    touch -t "20240102030$((STAMP % 10)).$((10 + STAMP % 50))" "$1"
    if [ $# -gt 1 ]; then chmod "$2" "$1"; fi
}

# put FILE CONTENT: FILE, holding the shared contents CONTENT, stamped.
put() {
    mkdir -p "$(dirname "$1")"
    cat "$WORK/$2" >"$1"
    stamp "$1"
}

# report GROUP...: an fclones report on stdout with one group per argument,
# each a space-separated list of paths.
report() {
    printf '{"groups":['
    gsep=''
    for g in "$@"; do
        printf '%s{"files":[' "$gsep"
        sep=''
        for f in $g; do
            printf '%s"%s"' "$sep" "$f"
            sep=','
        done
        printf ']}'
        gsep=','
    done
    printf ']}'
}

# Each scenario builds its tree under $1/tree and writes its report to $1/in.

scenario_metadata() {
    t=$1/tree
    put "$t/a" big
    put "$t/b" big
    put "$t/c" big
    xattr -w user.note "kept on the clone" "$t/c"
    xattr -w -x user.bytes "00 01 ff" "$t/c"
    chmod 640 "$t/c"
    chflags hidden "$t/c"
    chmod +a "everyone allow read" "$t/c"
    put "$t/sub/deeper/d" big
    chmod 604 "$t/sub/deeper/d"
    put "$t/s1" small
    put "$t/s2" small
    report "$t/a $t/b $t/c $t/sub/deeper/d" "$t/s1 $t/s2" >"$1/in"
}

scenario_skips() {
    t=$1/tree
    put "$t/a" big
    # Linked elsewhere: a clone would break the link.
    put "$t/linked" big
    ln "$t/linked" "$t/other-name"
    # Protected: immutable, append-only, and an ACL entry that denies
    # deleting it.
    put "$t/locked" big
    chflags uchg "$t/locked"
    put "$t/append-only" big
    chflags uappnd "$t/append-only"
    put "$t/no-delete" big
    chmod +a "everyone deny delete" "$t/no-delete"
    # Changed since the scan: the same size, the last byte different, past
    # the first megabyte the compare reads.
    put "$t/changed" big
    printf 'X' | dd of="$t/changed" bs=1 seek=1199999 conv=notrunc 2>/dev/null
    stamp "$t/changed"
    # A different size, and gone.
    put "$t/shorter" small
    # Unreadable.
    put "$t/unreadable" big
    chmod 000 "$t/unreadable"
    # In a directory the run cannot change, so the swap is refused.
    put "$t/fixed/dup" big
    chmod 555 "$t/fixed"
    # Reached through a symlinked directory.
    put "$t/real/dup" big
    ln -s real "$t/via"
    # A symlink to the canonical, and a directory.
    ln -s a "$t/link"
    mkdir "$t/dir"
    # One cloned among them, so the run is not all skips.
    put "$t/plain" big
    report "$t/a $t/linked $t/locked $t/append-only $t/no-delete $t/changed $t/shorter \
$t/gone $t/unreadable $t/fixed/dup $t/via/dup $t/link $t/dir $t/plain" >"$1/in"
}

scenario_locked_canonical() {
    t=$1/tree
    put "$t/a" big
    chflags uchg "$t/a"
    put "$t/b" big
    put "$t/s1" small
    put "$t/s2" small
    chmod +a "everyone deny delete" "$t/s1"
    report "$t/a $t/b" "$t/s1 $t/s2" >"$1/in"
}

# An ACL entry on the duplicate denying a change to its attributes, which
# the clone takes and which then refuses its creation time; and canonicals
# reached through a symlinked directory, or a symlink themselves.
scenario_odd() {
    t=$1/tree
    put "$t/a" big
    put "$t/denies" big
    chmod +a "everyone deny writeattr" "$t/denies"
    put "$t/plain" big
    put "$t/real/c" small
    ln -s real "$t/via"
    put "$t/d" small
    ln -s d "$t/to-d"
    put "$t/e" small
    report "$t/a $t/denies $t/plain" "$t/via/c $t/d" "$t/to-d $t/e" >"$1/in"
}

scenario_stats() {
    t=$1/tree
    put "$t/a" small
    put "$t/b" small
    printf '{"header":{"stats":{"redundant_file_size":5000,"redundant_file_count":1}},' >"$1/in"
    report "$t/a $t/b" | sed 's/^{//' >>"$1/in"
}

# More duplicates than a batch holds (swaps.h), twice over and three more,
# so the run settles full batches and one cut short by the end of the report.
scenario_many() {
    t=$1/tree
    files="$t/a"
    put "$t/a" small
    i=0
    while [ "$i" -lt 259 ]; do
        i=$((i + 1))
        cat "$WORK/small" >"$t/d$i"
        files="$files $t/d$i"
    done
    # shellcheck disable=SC2086  # one argument per file, as stamp sets times
    touch -t 202301020405.06 $files
    # shellcheck disable=SC2086
    touch -t 202401020304.05 $files
    report "$files" >"$1/in"
}

N=0
# paired LABEL SCENARIO [ARGS...]: SCENARIO built twice; lib/apply.py --apply
# on one tree and the engine on the other, each with ARGS and its own work
# directory, then the two compared. With RUNS set to 2 each tree is applied
# twice and the second runs compared, as a run over a tree already done.
paired() {
    label=$1
    scenario=$2
    shift 2
    N=$((N + 1))
    STAMP=0
    py="$WORK/$N/p"
    en="$WORK/$N/e"
    for side in "$py" "$en"; do
        mkdir -p "$side"
        STAMP=0
        "scenario_$scenario" "$side"
    done
    run=0
    while [ "$run" -lt "${RUNS:-1}" ]; do
        run=$((run + 1))
        py_rc=0
        python3 -B "$PYENGINE" --apply --work-dir "$py/work" "$@" <"$py/in" >"$py/out" \
            2>"$py/err" || py_rc=$?
        en_rc=0
        "$ENGINE" apply --apply --work-dir "$en/work" "$@" <"$en/in" >"$en/out" 2>"$en/err" \
            || en_rc=$?
    done
    for side in "$py" "$en"; do
        for stream in out err; do
            sed -e "s|$side|ROOT|g" \
                -e 's/^\(checking [0-9]* files in [0-9]* groups\) on [0-9]* threads*\.\.\.$/\1.../' \
                -e 's/\.apfsdedupe-[0-9a-f]\{32\}/.apfsdedupe-NAME/g' \
                -e 's/^\(note: not running as root, so\) [0-9]* processes/\1 N processes/' \
                "$side/$stream" >"$side/$stream.n"
        done
        "$BUILT/snapshot" "$side" | grep -v -e '^.in. ' -e '^.out' -e '^.err' >"$side.snap"
    done
    if [ "$py_rc" = "$en_rc" ] && cmp -s "$py/out.n" "$en/out.n" \
        && cmp -s "$py/err.n" "$en/err.n"; then
        pass "$label: the same status and output as lib/apply.py (status $en_rc)"
    else
        fail "$label: output differs from lib/apply.py (status $en_rc against $py_rc)"
        diff "$py/out.n" "$en/out.n" || true
        diff "$py/err.n" "$en/err.n" || true
    fi
    if cmp -s "$py.snap" "$en.snap"; then
        pass "$label: the same tree as lib/apply.py leaves"
    else
        fail "$label: the tree differs from what lib/apply.py leaves"
        diff "$py.snap" "$en.snap" || true
    fi
}

# lines FILE PATTERN: how many lines of FILE match the basic regex PATTERN.
lines() { grep -c -e "$2" "$1" || true; }

paired "metadata, verbose" metadata --verbose
# The case is only worth its compare if the run cloned what it should: the
# clones share the canonical's storage and kept their own metadata.
snap="$WORK/$N/e.snap"
if [ "$(lines "$snap" "share=s1$")" = 4 ] && [ "$(lines "$snap" "share=s2$")" = 2 ] \
    && grep -q "^'tree/c' f mode=640 .*flags=8000 .*xattr:user.bytes=.*xattr:user.note=.* acl=" \
        "$snap"; then
    pass "metadata: every duplicate shares its canonical's storage and kept its own metadata"
else
    fail "metadata: the engine's tree is not the one the case expects"
    cat "$snap"
fi
paired "metadata, quiet" metadata
RUNS=2 paired "metadata, a second run over a tree already done" metadata --verbose
paired "skips, verbose" skips --verbose
snap="$WORK/$N/e.snap"
if [ "$(lines "$snap" "share=s1$")" = 2 ] && [ "$(lines "$WORK/$N/e/err" '^skip ')" = 10 ]; then
    pass "skips: only the plain duplicate was cloned, and every other file was skipped"
else
    fail "skips: the engine's run is not the one the case expects"
    cat "$WORK/$N/e/err" "$snap"
fi
paired "skips, quiet" skips
paired "a protected canonical, and an ACL entry denying deletion" locked_canonical --verbose
paired "more duplicates than a batch holds" many
if [ "$(lines "$WORK/$N/e.snap" "share=s1$")" = 260 ]; then
    pass "more duplicates than a batch holds: every one shares the canonical's storage"
else
    fail "more duplicates than a batch holds: not every duplicate was cloned"
fi
paired "an ACL entry denying attribute changes, and canonicals behind symlinks" odd --verbose
paired "the scan's figures in the summary" stats --scan-seconds 75 --files-scanned 12

[ "$FAILED" -eq 0 ]
