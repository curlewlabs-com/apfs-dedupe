#!/bin/sh
# The compiled engine's apply on trees it really changes: for each tree, the
# status, stdout and stderr the run gives, and the tree it leaves: every
# file's bytes, which files share all their storage, mode, owner, flags,
# times, extended attributes and ACL, and what is left in the work directory
# (test/helpers/snapshot.c).
#
# A swap displaces a user's file, so each case here is a place an apply could
# go wrong on what a user's tree holds afterwards: a clone that lost its
# metadata, a file left as it was where it should have been replaced, or
# replaced where it should have been left, or a work directory left holding a
# file. test_apply_swap.sh covers the cases that need an injection library.
#
# The trees' contents and times are fixed, so a snapshot is the same on every
# run. Written out of the streams before the compare: each tree's own path,
# the probe's random work-file names, and the count of processes a run
# without root could not read, which changes between two runs; and out of the
# snapshot, the owner and group, which are whoever runs the suite, and the
# provenance attribute macOS puts on files some processes make.
#
# Run by test/test.sh: sh test/test_apply_trees.sh ENGINE BUILT, the engine
# under test and the directory holding the built test helpers.
set -eu

ENGINE=$1
BUILT=$2
WORK=$(mktemp -d /private/tmp/apfsdedupe-trees.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    chflags -R nouchg,nouappnd "$WORK" 2>/dev/null || true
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

# Contents the trees' files are made from: fixed, so the snapshot's hashes
# are, and a different line in each so the two never match.
yes 'the contents of the big files' | head -c 1200000 >"$WORK/big"
yes 'small' | head -c 5000 >"$WORK/small"
# The times stamp sets are local times; read in one zone, they are the same
# instants wherever the suite runs.
TZ=UTC0
export TZ
UG="uid=$(id -u) gid=$(stat -f %g "$WORK")"

# stamp FILE [MODE]: FILE's modification and creation times, fixed so every
# run gets the same, and MODE if given. A file the swap copies metadata from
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

# A duplicate in a directory whose files inherit an entry from it, with that
# entry beside one set on the file itself, and a duplicate with no ACL beside
# a canonical with entries of both kinds. The clones are made in the work
# directory, which has no ACL, so the copy is all that can give a clone an
# entry, inherited or not.
scenario_acl() {
    t=$1/tree
    mkdir -p "$t/shared"
    chmod +a "everyone allow read,file_inherit" "$t/shared"
    put "$t/shared/a" big
    chmod +a "user:daemon allow read" "$t/shared/a"
    put "$t/shared/b" big
    chmod +a "user:nobody allow read" "$t/shared/b"
    put "$t/plain" big
    report "$t/shared/a $t/shared/b $t/plain" >"$1/in"
}

# The quarantine attribute, which the metadata copy carries apart from the
# others: a canonical quarantined beside a duplicate that is not, the
# reverse, and both with different records.
Q1='0081;65000000;Safari;11111111-1111-1111-1111-111111111111'
Q2='0083;66000000;Chrome;22222222-2222-2222-2222-222222222222'
scenario_quarantine() {
    t=$1/tree
    for pair in canon dup both; do
        put "$t/$pair/a" small
        put "$t/$pair/b" small
    done
    xattr -w com.apple.quarantine "$Q1" "$t/canon/a"
    xattr -w com.apple.quarantine "$Q1" "$t/dup/b"
    xattr -w com.apple.quarantine "$Q1" "$t/both/a"
    xattr -w com.apple.quarantine "$Q2" "$t/both/b"
    report "$t/canon/a $t/canon/b" "$t/dup/a $t/dup/b" "$t/both/a $t/both/b" >"$1/in"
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
# applied LABEL SCENARIO RUNS [ARGS...]: SCENARIO built in a directory of its
# own and the engine's --apply run over it RUNS times, with ARGS; the last
# run must exit 0 with $WORK/want.out and $WORK/want.err as its streams, and
# leave the tree $WORK/want.snap describes.
applied() {
    label=$1
    scenario=$2
    runs=$3
    shift 3
    N=$((N + 1))
    STAMP=0
    root="$WORK/$N"
    mkdir -p "$root"
    "scenario_$scenario" "$root"
    run=0
    while [ "$run" -lt "$runs" ]; do
        run=$((run + 1))
        rc=0
        "$ENGINE" apply --apply --work-dir "$root/work" "$@" <"$root/in" >"$root/out" 2>"$root/err" \
            || rc=$?
    done
    for stream in out err; do
        sed -e "s|$root|ROOT|g" \
            -e 's/\.apfsdedupe-[0-9a-f]\{32\}/.apfsdedupe-NAME/g' \
            -e 's/^\(note: not running as root, so\) [0-9]* processes/\1 N processes/' \
            "$root/$stream" >"$root/$stream.n"
    done
    "$BUILT/snapshot" "$root" | grep -v -e '^.in. ' -e '^.out' -e '^.err' \
        | sed -e 's/ xattr:com\.apple\.provenance=[0-9a-f]*//' -e "s/ $UG / uid=U gid=G /" \
            >"$root.snap"
    if [ "$rc" = 0 ] && cmp -s "$WORK/want.out" "$root/out.n" && cmp -s "$WORK/want.err" "$root/err.n"; then
        pass "$label: status 0, and the output expected"
    else
        fail "$label: status $rc, or output not the one expected"
        diff "$WORK/want.out" "$root/out.n" || true
        diff "$WORK/want.err" "$root/err.n" || true
    fi
    if cmp -s "$WORK/want.snap" "$root.snap"; then
        pass "$label: the tree expected"
    else
        fail "$label: the tree is not the one expected"
        diff "$WORK/want.snap" "$root.snap" || true
    fi
}

cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/a -> ROOT/tree/b  (1.1 MiB allocated (1.1 MiB logical))
cloned ROOT/tree/a -> ROOT/tree/c  (1.1 MiB allocated (1.1 MiB logical))
cloned ROOT/tree/a -> ROOT/tree/sub/deeper/d  (1.1 MiB allocated (1.1 MiB logical))
cloned ROOT/tree/s1 -> ROOT/tree/s2  (8.0 KiB allocated (4.9 KiB logical))
reclaimed: 3.4 MiB allocated (3.4 MiB logical) across 4 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 6 files in 2 groups...
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=8 size=256
'tree/a' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164471.000000000 birth=1672632311.000000000 content=e1a72679ce255525 share=s1
'tree/b' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 content=e1a72679ce255525 share=s1
'tree/c' f mode=640 uid=U gid=G flags=8000 links=1 size=1200000 mtime=1704164593.000000000 birth=1672805113.000000000 xattr:user.bytes=d94a37186c0d38bf xattr:user.note=c11f2eca4f889428 acl=!#acl 1;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read; content=e1a72679ce255525 share=s1
'tree/s1' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164715.000000000 birth=1672977915.000000000 content=627a3ba4110087fa share=s2
'tree/s2' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164776.000000000 birth=1673064316.000000000 content=627a3ba4110087fa share=s2
'tree/sub' d mode=755 uid=U gid=G flags=0 links=3 size=96
'tree/sub/deeper' d mode=755 uid=U gid=G flags=0 links=3 size=96
'tree/sub/deeper/d' f mode=604 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164654.000000000 birth=1672891514.000000000 content=e1a72679ce255525 share=s1
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "metadata, verbose" metadata 1 --verbose

# The tree is the one the verbose run leaves.
cat >"$WORK/want.out" <<'EOF'
reclaimed: 3.4 MiB allocated (3.4 MiB logical) across 4 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 6 files in 2 groups...
EOF
applied "metadata, quiet" metadata 1

# The second run changes nothing, and has no swap to scan for writers.
cat >"$WORK/want.out" <<'EOF'
already saved by earlier clones: 3.4 MiB allocated (3.4 MiB logical) across 4 files
reclaimed: 0.0 B allocated (0.0 B logical) across 0 files
EOF
cat >"$WORK/want.err" <<'EOF'
checking 6 files in 2 groups...
EOF
applied "metadata, a second run over a tree already done" metadata 2 --verbose

# b keeps its own entry and the one it inherited, marked inherited, and none
# of a's; plain is given none of a's entries of either kind.
cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/shared/a -> ROOT/tree/shared/b  (1.1 MiB allocated (1.1 MiB logical))
cloned ROOT/tree/shared/a -> ROOT/tree/plain  (1.1 MiB allocated (1.1 MiB logical))
reclaimed: 2.3 MiB allocated (2.3 MiB logical) across 2 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 3 files in 1 groups...
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=4 size=128
'tree/plain' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164593.000000000 birth=1672805113.000000000 content=e1a72679ce255525 share=s1
'tree/shared' d mode=755 uid=U gid=G flags=0 links=4 size=128 acl=!#acl 1;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow,file_inherit:read;
'tree/shared/a' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164471.000000000 birth=1672632311.000000000 acl=!#acl 1;user:FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000001:daemon:1:allow:read;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow,inherited:read; content=e1a72679ce255525 share=s1
'tree/shared/b' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 acl=!#acl 1;user:FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE:nobody:-2:allow:read;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow,inherited:read; content=e1a72679ce255525 share=s1
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "ACLs: inherited entries kept, and none given to a duplicate that had none" acl 1 --verbose

# The snapshot holds each record's hash: the canonicals' are as they were.
cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/canon/a -> ROOT/tree/canon/b  (8.0 KiB allocated (4.9 KiB logical))
cloned ROOT/tree/dup/a -> ROOT/tree/dup/b  (8.0 KiB allocated (4.9 KiB logical))
cloned ROOT/tree/both/a -> ROOT/tree/both/b  (8.0 KiB allocated (4.9 KiB logical))
reclaimed: 24.0 KiB allocated (14.6 KiB logical) across 3 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 6 files in 3 groups...
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=5 size=160
'tree/both' d mode=755 uid=U gid=G flags=0 links=4 size=128
'tree/both/a' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164715.000000000 birth=1672977915.000000000 xattr:com.apple.quarantine=61e7eac25a769af0 content=627a3ba4110087fa share=s1
'tree/both/b' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164776.000000000 birth=1673064316.000000000 xattr:com.apple.quarantine=ea53ed5683b13d75 content=627a3ba4110087fa share=s1
'tree/canon' d mode=755 uid=U gid=G flags=0 links=4 size=128
'tree/canon/a' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164471.000000000 birth=1672632311.000000000 xattr:com.apple.quarantine=61e7eac25a769af0 content=627a3ba4110087fa share=s2
'tree/canon/b' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164532.000000000 birth=1672718712.000000000 content=627a3ba4110087fa share=s2
'tree/dup' d mode=755 uid=U gid=G flags=0 links=4 size=128
'tree/dup/a' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164593.000000000 birth=1672805113.000000000 content=627a3ba4110087fa share=s3
'tree/dup/b' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164654.000000000 birth=1672891514.000000000 xattr:com.apple.quarantine=61e7eac25a769af0 content=627a3ba4110087fa share=s3
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "quarantine: each duplicate keeps its own record, or none" quarantine 1 --verbose
# And each duplicate's record byte for byte.
q="$WORK/$N/tree"
got=""
for pair in canon dup both; do
    got="$got|$(xattr -p com.apple.quarantine "$q/$pair/b" 2>/dev/null || echo none)"
done
if [ "$got" = "|none|$Q1|$Q2" ]; then
    pass "quarantine: each duplicate's record, byte for byte"
else
    fail "quarantine: each duplicate's record, byte for byte (got '$got')"
fi

# snap ROOT: the snapshot of ROOT, written as applied writes it.
snap() {
    "$BUILT/snapshot" "$1" | grep -v -e '^.in. ' -e '^.out' -e '^.err' \
        | sed -e 's/ xattr:com\.apple\.provenance=[0-9a-f]*//' -e "s/ $UG / uid=U gid=G /"
}

# as_they_were LABEL CANON_MODE DUP_MODE: a run over pairs whose canonical
# has CANON_MODE and whose duplicate has DUP_MODE, one pair for each place an
# attribute can be: on neither file, on one, or a quarantine record on both.
# The clone is made from the canonical and takes the duplicate's metadata,
# so a mode without owner-write on either side is in the way of an attribute
# set on the clone. Each duplicate is cloned, and every file is as it was
# but for the storage its pair now shares.
as_they_were() {
    label=$1
    N=$((N + 1))
    STAMP=0
    root="$WORK/$N"
    t=$root/tree
    for pair in plain note-dup note-canon q-canon q-dup q-both; do
        put "$t/$pair/a" small
        put "$t/$pair/b" small
    done
    xattr -w user.note "the duplicate's" "$t/note-dup/b"
    xattr -w user.note "the canonical's" "$t/note-canon/a"
    xattr -w com.apple.quarantine "$Q1" "$t/q-canon/a"
    xattr -w com.apple.quarantine "$Q1" "$t/q-dup/b"
    xattr -w com.apple.quarantine "$Q1" "$t/q-both/a"
    xattr -w com.apple.quarantine "$Q2" "$t/q-both/b"
    chmod "$2" "$t"/*/a
    chmod "$3" "$t"/*/b
    report "$t/plain/a $t/plain/b" "$t/note-dup/a $t/note-dup/b" \
        "$t/note-canon/a $t/note-canon/b" "$t/q-canon/a $t/q-canon/b" \
        "$t/q-dup/a $t/q-dup/b" "$t/q-both/a $t/q-both/b" >"$root/in"
    snap "$root" | sed 's/ share=[^ ]*//' >"$root.before.n"
    rc=0
    "$ENGINE" apply --apply --verbose --work-dir "$root/work" <"$root/in" >"$root/out" 2>"$root/err" \
        || rc=$?
    snap "$root" | grep -v "^'work'" >"$root.after"
    if [ "$rc" = 0 ] && [ "$(grep -c '^cloned ' "$root/out")" = 6 ] \
        && [ "$(grep -c "^'tree/.*' f .* share=s" "$root.after")" = 12 ]; then
        pass "$label: every duplicate cloned"
    else
        fail "$label: every duplicate cloned (status $rc)"
        cat "$root/err"
    fi
    if sed 's/ share=[^ ]*//' "$root.after" | cmp -s "$root.before.n" -; then
        pass "$label: every file as it was"
    else
        fail "$label: every file as it was"
        sed 's/ share=[^ ]*//' "$root.after" | diff "$root.before.n" - || true
    fi
}

as_they_were "read-only: a canonical 644 and a duplicate 444" 644 444
as_they_were "read-only: a canonical 444 and a duplicate 444" 444 444
as_they_were "read-only: a canonical 444 and a duplicate 644" 444 644
as_they_were "read-only: a canonical 555 and a duplicate 555" 555 555

# Compressed files, which hold their bytes apart from the data stream: no
# clone is made from a compressed canonical (dedupe.c says why), and a
# compressed duplicate of a plain canonical is cloned. Neither the walk nor
# the inspection can make a compressed file, so the pairs are clones and
# plain copies of one that compressed.sh finds.
# shellcheck source=test/compressed.sh
. "$(dirname "$0")/compressed.sh"
z="$WORK/compressed"
mkdir -p "$z"
compressed_files "$z" >"$z/files"
zsource=$(head -n 1 "$z/files")
# The first field of each case on one pair is the flags the pair was built
# with, canonical then duplicate, read before the engine runs: the cases act
# on copies of the file the finder checked. With no compressed file, the
# cases fail.
if [ -n "$zsource" ]; then
    cp -c "$zsource" "$z/source"
    t="$z/tree"
    mkdir -p "$t"
    cp -c "$z/source" "$t/mixed-canonical"
    cat "$z/source" >"$t/mixed-duplicate"
    cp -c "$z/source" "$t/both-canonical"
    cp -c "$z/source" "$t/both-duplicate"
    cat "$z/source" >"$t/plain-canonical"
    cp -c "$z/source" "$t/plain-duplicate"
    # inode_now NAME: "kept" if NAME is the file it was, "replaced" if not.
    inode_now() { if [ "$(stat -f %i "$t/$1")" = "$(cat "$z/$1.ino")" ]; then echo kept; else echo replaced; fi; }
    is_compressed() { if compressed "$t/$1"; then echo compressed; else echo plain; fi; }
    for kind in mixed both plain; do
        echo "$(is_compressed "$kind-canonical")/$(is_compressed "$kind-duplicate")" >"$z/$kind.built"
    done
    report "$t/mixed-canonical $t/mixed-duplicate" "$t/both-canonical $t/both-duplicate" \
        "$t/plain-canonical $t/plain-duplicate" >"$z/in"
    for f in mixed-duplicate both-duplicate plain-duplicate; do
        stat -f %i "$t/$f" >"$z/$f.ino"
    done
    rc=0
    "$ENGINE" apply --apply --verbose --work-dir "$z/work" <"$z/in" >"$z/out" 2>"$z/err" || rc=$?
    assert_eq "compressed: a plain duplicate of a compressed canonical is left as it is, and why said" \
        "$(cat "$z/mixed.built"):$rc:$(inode_now mixed-duplicate):$(is_compressed mixed-duplicate):$(cmp -s "$z/source" "$t/mixed-duplicate" && echo same):$(ls -A "$z/work"):$(grep -c "^skip $t/mixed-duplicate: its canonical is compressed; skipped without cloning\$" "$z/err"):$(grep -c '^  2  their canonical is compressed' "$z/out")" \
        "compressed/plain:0:kept:plain:same::1:1"
    assert_eq "compressed: a compressed duplicate of a compressed canonical is left as it is, and why said" \
        "$(cat "$z/both.built"):$(inode_now both-duplicate):$(is_compressed both-duplicate):$(cmp -s "$z/source" "$t/both-duplicate" && echo same):$(grep -c "^skip $t/both-duplicate: its canonical is compressed; skipped without cloning\$" "$z/err")" \
        "compressed/compressed:kept:compressed:same:1"
    assert_eq "compressed: a compressed duplicate of a plain canonical is cloned" \
        "$(cat "$z/plain.built"):$(inode_now plain-duplicate):$(cmp -s "$z/source" "$t/plain-duplicate" && echo same)" \
        "plain/compressed:replaced:same"
    # A second run changes nothing: the clone made is plain, with an extent
    # map, so it is counted as saved.
    for f in mixed-duplicate both-duplicate plain-duplicate; do
        stat -f %i "$t/$f" >"$z/$f.ino"
    done
    rc=0
    "$ENGINE" apply --apply --work-dir "$z/work" <"$z/in" >"$z/out" 2>"$z/err" || rc=$?
    assert_eq "compressed: a second run over the pairs clones nothing, and counts the clone as saved" \
        "$rc:$(inode_now mixed-duplicate):$(inode_now both-duplicate):$(inode_now plain-duplicate):$(grep -c '^reclaimed: .* across 0 files$' "$z/out"):$(grep -c '^already saved by earlier clones: .* across 1 files$' "$z/out")" \
        "0:kept:kept:kept:1:1"
else
    fail "compressed: a plain duplicate of a compressed canonical is left as it is, and why said (no compressed file could be made or found)"
    fail "compressed: a compressed duplicate of a compressed canonical is left as it is, and why said (no compressed file could be made or found)"
    fail "compressed: a compressed duplicate of a plain canonical is cloned (no compressed file could be made or found)"
    fail "compressed: a second run over the pairs clones nothing, and counts the clone as saved (no compressed file could be made or found)"
fi

# An empty quarantine record: its size is 0, and a read of capacity 0 is a
# size query, which would hand the set a size and not the record.
N=$((N + 1))
root="$WORK/$N"
put "$root/tree/a" small
put "$root/tree/b" small
xattr -w com.apple.quarantine "" "$root/tree/b"
report "$root/tree/a $root/tree/b" >"$root/in"
ino=$(stat -f %i "$root/tree/b")
rc=0
"$ENGINE" apply --apply --work-dir "$root/work" <"$root/in" >"$root/out" 2>"$root/err" || rc=$?
got="$rc:$(xattr -px com.apple.quarantine "$root/tree/b" 2>&1 | tr -d ' \n')"
if [ "$got" = "0:" ] && [ "$(stat -f %i "$root/tree/b")" != "$ino" ]; then
    pass "quarantine: an empty record kept, and the duplicate cloned"
else
    fail "quarantine: an empty record kept, and the duplicate cloned (got '$got')"
fi

cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/a -> ROOT/tree/plain  (1.1 MiB allocated (1.1 MiB logical))
reclaimed: 1.1 MiB allocated (1.1 MiB logical) across 1 files
skipped: 10 files
  2  unreadable (privacy protection or permissions)
  1  reached through a symlinked path component
  1  hard-linked elsewhere (a clone would break the link)
  2  changed between the scan and the clone
  3  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
  1  could not be examined
  to include privacy-protected folders (Desktop, Documents, Downloads, ...), run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run cannot reach them
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 14 files in 1 groups...
skip ROOT/tree/linked: hard-linked (2 links); cloning would break the link and reclaim nothing
skip ROOT/tree/locked: immutable or undeletable; skipped without cloning
skip ROOT/tree/append-only: immutable or undeletable; skipped without cloning
skip ROOT/tree/no-delete: an ACL entry denies deleting it; skipped without cloning
skip ROOT/tree/changed: changed since scan, no longer identical to ROOT/tree/a
skip ROOT/tree/shorter: changed since scan, no longer identical to ROOT/tree/a
skip ROOT/tree/gone: [Errno 2] No such file or directory: 'ROOT/tree/gone'
skip ROOT/tree/unreadable: [Errno 13] Permission denied: 'unreadable'
skip ROOT/tree/fixed/dup: [Errno 13] Permission denied
skip ROOT/tree/via/dup: cannot open parent dir: [Errno 62] Too many levels of symbolic links: 'ROOT/tree/via'
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=17 size=544
'tree/a' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164471.000000000 birth=1672632311.000000000 content=e1a72679ce255525 share=s2
'tree/append-only' f mode=644 uid=U gid=G flags=4 links=1 size=1200000 mtime=1704164654.000000000 birth=1672891514.000000000 content=e1a72679ce255525 share=-
'tree/changed' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164837.000000000 birth=1673064316.000000000 content=e1a6f479ce25002f share=-
'tree/dir' d mode=755 uid=U gid=G flags=0 links=2 size=64
'tree/fixed' d mode=555 uid=U gid=G flags=0 links=3 size=96
'tree/fixed/dup' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164420.000000000 birth=1672632320.000000000 content=e1a72679ce255525 share=-
'tree/link' l mode=755 uid=U gid=G flags=0 links=1 size=1
'tree/linked' f mode=644 uid=U gid=G flags=0 links=2 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 content=e1a72679ce255525 share=s1
'tree/locked' f mode=644 uid=U gid=G flags=2 links=1 size=1200000 mtime=1704164593.000000000 birth=1672805113.000000000 content=e1a72679ce255525 share=-
'tree/no-delete' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164715.000000000 birth=1672977915.000000000 acl=!#acl 1;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete; content=e1a72679ce255525 share=-
'tree/other-name' f mode=644 uid=U gid=G flags=0 links=2 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 content=e1a72679ce255525 share=s1
'tree/plain' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164542.000000000 birth=1672805122.000000000 content=e1a72679ce255525 share=s2
'tree/real' d mode=755 uid=U gid=G flags=0 links=3 size=96
'tree/real/dup' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164481.000000000 birth=1672718721.000000000 content=e1a72679ce255525 share=-
'tree/shorter' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164898.000000000 birth=1673237118.000000000 content=627a3ba4110087fa share=-
'tree/unreadable' f mode=0 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164959.000000000 birth=1672545919.000000000 content=unreadable share=-
'tree/via' l mode=755 uid=U gid=G flags=0 links=1 size=4
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "skips, verbose" skips 1 --verbose

# The tree is the one the verbose run leaves.
cat >"$WORK/want.out" <<'EOF'
reclaimed: 1.1 MiB allocated (1.1 MiB logical) across 1 files
skipped: 10 files
  2  unreadable (privacy protection or permissions)
  1  reached through a symlinked path component
  1  hard-linked elsewhere (a clone would break the link)
  2  changed between the scan and the clone
  3  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
  1  could not be examined
  to include privacy-protected folders (Desktop, Documents, Downloads, ...), run apfs-dedupe yourself from a terminal with Full Disk Access; a scheduled run cannot reach them
  re-run with --verbose to list every skipped file
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 14 files in 1 groups...
EOF
applied "skips, quiet" skips 1

cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/s1 -> ROOT/tree/s2  (8.0 KiB allocated (4.9 KiB logical))
reclaimed: 8.0 KiB allocated (4.9 KiB logical) across 1 files
skipped: 1 files
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 4 files in 2 groups...
skip ROOT/tree/b: its canonical ROOT/tree/a is immutable or undeletable; skipped without cloning
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=6 size=192
'tree/a' f mode=644 uid=U gid=G flags=2 links=1 size=1200000 mtime=1704164471.000000000 birth=1672632311.000000000 content=e1a72679ce255525 share=-
'tree/b' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 content=e1a72679ce255525 share=-
'tree/s1' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164593.000000000 birth=1672805113.000000000 acl=!#acl 1;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete; content=627a3ba4110087fa share=s1
'tree/s2' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164654.000000000 birth=1672891514.000000000 content=627a3ba4110087fa share=s1
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "a protected canonical, and an ACL entry denying deletion" locked_canonical 1 --verbose

# Every duplicate is cloned, with its own times kept.
cat >"$WORK/want.out" <<'EOF'
reclaimed: 2.0 MiB allocated (1.2 MiB logical) across 259 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 260 files in 1 groups...
EOF
{
    printf '%s\n' "'tree' d mode=755 uid=U gid=G flags=0 links=262 size=8384" "'tree/a' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164645.000000000 birth=1672632306.000000000 content=627a3ba4110087fa share=s1"
    i=0
    while [ "$i" -lt 259 ]; do
        i=$((i + 1))
        echo "d$i"
    done | LC_ALL=C sort | sed "s/.*/'tree\/&' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164645.000000000 birth=1672632306.000000000 content=627a3ba4110087fa share=s1/"
    printf '%s\n' "'work' d mode=700 uid=U gid=G flags=0 links=2 size=64"
} >"$WORK/want.snap"
applied "more duplicates than a batch holds" many 1

cat >"$WORK/want.out" <<'EOF'
cloned ROOT/tree/a -> ROOT/tree/plain  (1.1 MiB allocated (1.1 MiB logical))
reclaimed: 1.1 MiB allocated (1.1 MiB logical) across 1 files
skipped: 2 files
  1  reached through a symlinked path component
  1  protected: immutable, append-only or undeletable, or an ACL entry denies deleting them or changing their attributes, they or their canonical, or their owner, group, mode or ACL could not be given to a clone (left as they are)
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 7 files in 3 groups...
skip ROOT/tree/denies: [Errno 13] cannot set the creation time: Permission denied; left as it is
skip ROOT/tree/d: [Errno 62] Too many levels of symbolic links: 'ROOT/tree/via/c'
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=10 size=320
'tree/a' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164471.000000000 birth=1672632311.000000000 content=e1a72679ce255525 share=s1
'tree/d' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164715.000000000 birth=1672977915.000000000 content=627a3ba4110087fa share=-
'tree/denies' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164532.000000000 birth=1672718712.000000000 acl=!#acl 1;group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:writeattr; content=e1a72679ce255525 share=-
'tree/e' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164776.000000000 birth=1673064316.000000000 content=627a3ba4110087fa share=-
'tree/plain' f mode=644 uid=U gid=G flags=0 links=1 size=1200000 mtime=1704164593.000000000 birth=1672805113.000000000 content=e1a72679ce255525 share=s1
'tree/real' d mode=755 uid=U gid=G flags=0 links=3 size=96
'tree/real/c' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164654.000000000 birth=1672891514.000000000 content=627a3ba4110087fa share=-
'tree/to-d' l mode=755 uid=U gid=G flags=0 links=1 size=1
'tree/via' l mode=755 uid=U gid=G flags=0 links=1 size=4
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "an ACL entry denying attribute changes, and canonicals behind symlinks" odd 1 --verbose

cat >"$WORK/want.out" <<'EOF'
scanned: 12 files in 1m15s
duplicates found by fclones: 4.9 KiB logical in 1 files
reclaimed: 8.0 KiB allocated (4.9 KiB logical) across 1 files
note: not running as root, so N processes could not be read to check for open files.
      A file one of them is writing could lose data. A run with sudo is expected to read every process, and stops and says so if it cannot.
EOF
cat >"$WORK/want.err" <<'EOF'
checking 2 files in 1 groups...
EOF
cat >"$WORK/want.snap" <<'EOF'
'tree' d mode=755 uid=U gid=G flags=0 links=4 size=128
'tree/a' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164471.000000000 birth=1672632311.000000000 content=627a3ba4110087fa share=s1
'tree/b' f mode=644 uid=U gid=G flags=0 links=1 size=5000 mtime=1704164532.000000000 birth=1672718712.000000000 content=627a3ba4110087fa share=s1
'work' d mode=700 uid=U gid=G flags=0 links=2 size=64
EOF
applied "the scan's figures in the summary" stats 1 --scan-seconds 75 --files-scanned 12

# ---- the pool ----

# one_thread ARG...: the engine with ARG..., on one thread, ended after a
# minute: files.dylib refuses it threads, and with no state file but the
# bound changes nothing else.
one_thread() {
    mkdir -p "$WORK/one-thread"
    echo 60 >"$WORK/one-thread/alarm"
    DYLD_INSERT_LIBRARIES="$BUILT/files.dylib" INJECT_STATE="$WORK/one-thread" "$ENGINE" "$@"
}

# bounded ARG...: the engine with ARG... on its threads, ended after a
# minute: sysctl.dylib is loaded for its bound alone.
bounded() {
    mkdir -p "$WORK/bound"
    echo 60 >"$WORK/bound/alarm"
    DYLD_INSERT_LIBRARIES="$BUILT/sysctl.dylib" INJECT_STATE="$WORK/bound" "$ENGINE" "$@"
}

# The pool's threads inspect files ahead of the apply, and the apply takes
# each inspection in report order (pool.c). Here the groups' duplicates cost
# the inspection different amounts (a copy to map, a name that is not there,
# a hard link, a directory), so inspections finish out of order, and the dry
# run's plan and --verbose lines must be those of the run on one thread. A
# pool that handed results back in the order they finished would give a
# file another's inspection. Such a pool failed every one of twenty runs
# with eight groups here; forty leave room for a Mac with fewer cores.
p="$WORK/pool-order"
mkdir -p "$p/tree"
{
    printf '{"groups":['
    k=0
    while [ "$k" -lt 40 ]; do
        printf same >"$p/tree/c$k"
        case $((k % 4)) in
            0) printf same >"$p/tree/d$k" ;;
            2) printf same >"$p/tree/d$k" && ln "$p/tree/d$k" "$p/tree/link$k" ;;
            3) mkdir "$p/tree/d$k" ;;
        esac
        [ "$k" -eq 0 ] || printf ','
        printf '{"files":["%s","%s"]}' "$p/tree/c$k" "$p/tree/d$k"
        k=$((k + 1))
    done
    printf ']}'
} >"$p/in"
rc=0
bounded apply --verbose <"$p/in" >"$p/out" 2>"$p/err" || rc=$?
one_rc=0
one_thread apply --verbose <"$p/in" >"$p/one.out" 2>"$p/one.err" || one_rc=$?
assert_eq "pool: a dry run's plan and skip lines are the one thread's, whatever order inspections finish in" \
    "$rc:$(cmp -s "$p/out" "$p/one.out" && echo same):$(cmp -s "$p/err" "$p/one.err" && echo same):$(grep -c '^would clone ' "$p/out")" \
    "$one_rc:same:same:10"

# A group larger than the window the inspection runs ahead in (INSPECT_AHEAD
# in apply.c): the apply takes each inspection, and frees its place, before
# it puts the next, so a group of any size goes through. A main thread that
# waited for a whole group's inspections before taking any would wait for
# ever here, and the bound ends it. One file more than the window is all
# it takes, and names that are not there are the cheapest files the
# inspection can be given. The same input on one thread must give the same
# answer: there the main thread works each item out itself when it comes to
# it, so a slot left marked done when the ring wraps hands back the item a
# window earlier, where the threads may already have rewritten the slot.
p="$WORK/pool-group"
mkdir -p "$p"
printf same >"$p/canonical"
{
    printf '{"groups":[{"files":["%s"' "$p/canonical"
    k=0
    while [ "$k" -lt 1024 ]; do
        printf ',"%s"' "$p/gone$k"
        k=$((k + 1))
    done
    printf ']}]}'
} >"$p/in"
rc=0
bounded apply <"$p/in" >"$p/out" 2>"$p/err" || rc=$?
one_rc=0
one_thread apply <"$p/in" >"$p/one.out" 2>"$p/one.err" || one_rc=$?
assert_eq "pool: a group larger than the inspection's window goes through" \
    "$rc:$(grep -c '^  1024  could not be examined' "$p/out"):$one_rc:$(grep -c '^  1024  could not be examined' "$p/one.out")" \
    "0:1:0:1"

# The same canonical and duplicate in two groups, with a batch of other
# swaps between them (SETTLE_MAX_PENDING in swaps.h), so the first swap of d
# has settled when the second group's turn comes. The pool can inspect d
# for the second group before that swap or after it, and either way d is
# replaced once: inspected after, it is a clone already; inspected before,
# the file at its path is no longer the one inspected (dedupe.c).
p="$WORK/pool-twice"
mkdir -p "$p/tree"
printf twice >"$p/tree/c"
printf twice >"$p/tree/d"
{
    printf '{"groups":[{"files":["%s","%s"]}' "$p/tree/c" "$p/tree/d"
    k=0
    while [ "$k" -lt 128 ]; do
        printf 'other%s' "$k" >"$p/tree/o$k"
        printf 'other%s' "$k" >"$p/tree/p$k"
        printf ',{"files":["%s","%s"]}' "$p/tree/o$k" "$p/tree/p$k"
        k=$((k + 1))
    done
    printf ',{"files":["%s","%s"]}]}' "$p/tree/c" "$p/tree/d"
} >"$p/in"
rc=0
bounded apply --apply --work-dir "$p/work" <"$p/in" >"$p/out" 2>"$p/err" || rc=$?
assert_eq "pool: a duplicate in two groups is replaced once, whenever its second inspection ran" \
    "$rc:$(grep '^reclaimed' "$p/out" | sed 's/.* across //'):$("$BUILT/fileops" shares "$p/tree/c" "$p/tree/d"):$(ls -A "$p/work")" \
    "0:129 files:ok shares:"

# A dry run whose main thread's first inspection waits until a thread of
# the pool has inspected a file (test/inject/threads.c): a pool whose
# threads took no item, the main thread working every file itself, would
# pass every other case here and only run slower; here the bound ends it.
p="$WORK/pool-order"
mkdir -p "$p/held"
echo 60 >"$p/held/alarm"
find "$p/tree" -type f >"$p/held/hold-main"
rc=0
DYLD_INSERT_LIBRARIES="$BUILT/threads.dylib" INJECT_STATE="$p/held" "$ENGINE" apply <"$p/in" >"$p/held.out" 2>&1 || rc=$?
assert_eq "pool: the pool's threads inspect files" "$rc:$(grep -c '^would clone ' "$p/held.out")" "0:10"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
