#!/bin/sh
# The prefilter: which files fclones is spared from hashing, and why that is
# safe.
#
# The prefilter withholds a file from fclones only when APFS says it reads the
# same data stream as another file of the same size. These cases pin that
# claim to the volume the suite runs on (every kind of change must move a file
# off the shared stream), check the engine's getattrlistbulk decoding against
# what stat says, and check every case where a file must still be hashed. The
# --exclude approximations are checked against real fclones, since fclones is
# what applies the patterns.
#
# How the apply merges the withheld sets back into fclones' groups is
# test/test_report.sh's, through the engine's own reader, and the wrapper's
# end-to-end prefilter runs are test/test.sh's.
#
# Run by test/test.sh: sh test/test_prefilter.sh ENGINE BUILT, the engine
# under test and the directory holding the built test helpers and libraries.
set -eu

ENGINE=$1
BUILT=$2
PROBE="$BUILT/fs_probe"
WORK=$(mktemp -d /private/tmp/apfsdedupe-prefilter.XXXXXX)
# As in test/test.sh, a run that stopped short, at an unset variable or a
# signal, exits nonzero after its cleanup.
RUN_COMPLETE=0
# A case leaves a directory with no permissions; owner access is all the
# removal needs.
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"; exit "$_trap_rc"' EXIT INT TERM
# Nothing here reaches fclones' cache; a scratch HOME keeps it so.
HOME="$WORK/home"
export HOME

FAILED=0
pass() { printf 'PASS: prefilter: %s\n' "$1"; }
fail() {
    printf 'FAIL: prefilter: %s\n' "$1"
    FAILED=1
}
assert_eq() { # assert_eq LABEL ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}
assert_true() { # assert_true LABEL COMMAND...: the command succeeds
    _label=$1
    shift
    if "$@"; then pass "$_label"; else fail "$_label"; fi
}

# field FILE N: field N of FILE's line in its directory's listing by the engine's decoder.
field() {
    "$PROBE" list "$(dirname "$1")" | awk -F '\t' -v name="$(basename "$1")" -v n="$2" \
        '$1 == name { print $n }'
}
same_stream() { # same_stream A B: both report one clone id
    _id=$(field "$1" 6)
    [ -n "$_id" ] && [ "$_id" != - ] && [ "$_id" = "$(field "$2" 6)" ]
}
different_stream() { # different_stream A B: both report a clone id, and the two differ
    _ia=$(field "$1" 6)
    _ib=$(field "$2" 6)
    [ -n "$_ia" ] && [ "$_ia" != - ] && [ -n "$_ib" ] && [ "$_ib" != - ] && [ "$_ia" != "$_ib" ]
}

# prefilter ARG...: runs the engine's prefilter with --shared-out, setting rc
# and err, with what it offered in $OFFERED and the shared file in $SHARED.
OFFERED="$WORK/offered"
SHARED="$WORK/shared"
prefilter() {
    rm -f "$OFFERED" "$SHARED"
    rc=0
    err=$("$ENGINE" prefilter "$@" --shared-out "$SHARED" 2>&1 >"$OFFERED") || rc=$?
}
offered() { cat "$OFFERED"; }
shared() { cat "$SHARED" 2>/dev/null || echo "(no shared file)"; }
NONE='{"withheld": 0, "groups": []}'
# reach: every regular file fclones would read from what was offered, sorted;
# it walks an offered directory whole.
reach() {
    while IFS= read -r p; do
        if [ -d "$p" ] && [ ! -L "$p" ]; then
            find "$p" -type f
        else
            printf '%s\n' "$p"
        fi
    done <"$OFFERED" | sort
}
in_reach() { # in_reach PATH...: each is among what fclones reads
    _reach=$(reach)
    for _p in "$@"; do
        printf '%s\n' "$_reach" | grep -qxF "$_p" || return 1
    done
}
is_offered() { # is_offered PATH...: each is a line of what was offered
    for _p in "$@"; do grep -qxF "$_p" "$OFFERED" || return 1; done
}
not_offered() { # not_offered PATH...: neither PATH nor anything below it is offered
    for _p in "$@"; do
        if grep -qxF "$_p" "$OFFERED" || grep -qF "$_p/" "$OFFERED"; then return 1; fi
    done
}
# not_line PATH: PATH is not offered as itself.
not_line() { ! grep -qxF "$1" "$OFFERED"; }
offered_whole() { # offered_whole DIR: DIR is offered, and nothing below it on its own
    is_offered "$1" && ! grep -qF "$1/" "$OFFERED"
}
# group_files FILE FIRST: from each group in the JSON at FILE, fclones' report
# or the shared file, its files from index FIRST on, one per line.
group_files() {
    _g=0
    while _n=$(plutil -extract "groups.$_g.files" raw -o - "$1" 2>/dev/null); do
        _i=$2
        while [ "$_i" -lt "$_n" ]; do
            plutil -extract "groups.$_g.files.$_i" raw -o - "$1"
            _i=$((_i + 1))
        done
        _g=$((_g + 1))
    done
}
withheld() { group_files "$SHARED" 1 | sort; }
body() { head -c "$1" /dev/urandom; }

# ---- the claim the prefilter rests on, on this volume ----
# A clone shares its source's clone id, and every way of changing either file
# gives the changed one a new id, so an equal id never hides different bytes.
d="$WORK/semantics"
mkdir -p "$d"
a="$d/a"
b="$d/b"
fresh() {
    rm -f "$a" "$b"
    body 3145728 >"$a"
    cp -c "$a" "$b"
}
fresh
assert_true "a clone shares its source's clone id" same_stream "$a" "$b"
ra=$(field "$a" 7)
rb=$(field "$b" 7)
case "$ra" in
    *[!0-9]* | "") fail "a clone's refcount counts both files (got '$ra')" ;;
    *) assert_true "a clone's refcount counts both files" test "$ra" -ge 2 -a "$ra" = "$rb" ;;
esac
cat "$a" >"$d/plain"
assert_true "a plain copy has its own clone id" different_stream "$a" "$d/plain"
rm "$d/plain"

# No change goes on past a command that failed: moves runs it inside
# assert_true's if, where set -e does not stop the script, so a failure
# dropped there could leave the rest to move the clone id. rewrite_other's
# dd writes nothing if body gives it nothing.
rewrite_same() { dd if="$1" of="$1" bs=4096 skip=256 seek=256 count=1 conv=notrunc 2>/dev/null; }
rewrite_other() { body 4096 | dd of="$1" bs=4096 seek=1 count=1 conv=notrunc 2>/dev/null; }
append() { printf x >>"$1"; }
truncate_and_regrow() { "$PROBE" truncate "$1" 1048576 && body 2097152 >>"$1"; }
extend_with_hole() {
    _size=$((3145728 + 4096))
    "$PROBE" truncate "$1" "$_size"
}
mmap_write() { "$PROBE" mmap-write "$1" 5000; }
punch_hole() { "$PROBE" punch "$1" 1048576 1048576; }
# moves CHANGE FILE OTHER: the pair shares one clone id, and once CHANGE has
# changed FILE, FILE and OTHER have different ones. A pair that did not share
# to begin with fails the case, whatever the change does. Each pair is made
# by fresh at the loop's top level, where set -e stops the script if it
# fails.
moves() { same_stream "$a" "$b" && "$1" "$2" && different_stream "$2" "$3"; }
for change in "rewriting a block with the same bytes:rewrite_same" \
    "rewriting a block with other bytes:rewrite_other" "appending:append" \
    "truncating then regrowing:truncate_and_regrow" "extending with a hole:extend_with_hole" \
    "a write through a mapping:mmap_write" "punching a hole:punch_hole"; do
    fresh
    assert_true "${change%%:*} (clone) moves it to a new clone id" moves "${change#*:}" "$b" "$a"
    fresh
    assert_true "${change%%:*} (source) moves it to a new clone id" moves "${change#*:}" "$a" "$b"
done
fresh
extend_with_hole "$b"
assert_eq "extending with a hole changes the size, not only the stream" "$(stat -f %z "$b")" \
    "$((3145728 + 4096))"

# ---- the engine's records, decoded, say what stat says ----
d="$WORK/decode"
mkdir -p "$d/sub"
head -c 12345 /dev/zero >"$d/f"
: >"$d/empty"
ln "$d/f" "$d/hard"
ln -s f "$d/link"
listing=$("$PROBE" list "$d")
assert_eq "decode: every entry listed" "$(printf '%s\n' "$listing" | cut -f 1 | sort | tr '\n' ' ')" \
    "empty f hard link sub "
assert_eq "decode: a file's type, device, links and size" "$(field "$d/f" 2) $(field "$d/f" 3) $(field "$d/f" 4) $(field "$d/f" 5)" \
    "file $(stat -f %d "$d/f") 2 12345"
assert_eq "decode: an empty file has size 0" "$(field "$d/empty" 5)" "0"
assert_eq "decode: a directory, not a mount point" "$(field "$d/sub" 2) $(field "$d/sub" 8)" "dir -"
assert_eq "decode: a symlink is neither a file nor a directory" "$(field "$d/link" 2)" "other"
mkdir "$d/many"
awk 'BEGIN { for (i = 0; i < 3000; i++) printf "file-with-a-longish-name-%05d\n", i }' >"$WORK/names"
(cd "$d/many" && xargs touch <"$WORK/names")
assert_eq "decode: a directory larger than one buffer is listed whole, each name once" \
    "$("$PROBE" list "$d/many" | cut -f 1 | sort | cksum)" "$(cksum <"$WORK/names")"

# ---- what is offered and what is withheld ----
d="$WORK/walk"
mkdir -p "$d/deep/er" "$d/other/x"
body 65536 >"$d/a"
cp -c "$d/a" "$d/deep/er/b"
cp -c "$d/a" "$d/deep/c"
cat "$d/a" >"$d/plain"
printf s >"$d/deep/er/sibling"
printf y >"$d/other/x/y"
prefilter --scope "$d" --min 1
assert_eq "walk: a clone set is one set, listed as fclones lists a group" "$rc:$(shared)" \
    "0:{\"withheld\": 2, \"groups\": [{\"file_len\": 65536, \"files\": [\"$d/a\", \"$d/deep/c\", \"$d/deep/er/b\"]}]}"
assert_eq "walk: fclones reaches exactly the files not withheld" "$(reach | tr '\n' ' ')" \
    "$(find "$d" -type f | grep -vxF -e "$d/deep/c" -e "$d/deep/er/b" | sort | tr '\n' ' ')"
assert_true "walk: the set's first file is offered" in_reach "$d/a"
assert_true "walk: a subtree holding nothing withheld is offered as one directory" offered_whole "$d/other"
prefilter --scope "$d/other" --min 1
assert_eq "walk: a scope holding nothing withheld offers nothing, so the plain walk runs" \
    "$rc:$(offered):$(shared)" "0::$NONE"

# fclones lists a group by path, a shallower path first, and the apply clones
# from the first file listed. This set's oldest file is its deepest, so
# offering by age would hand the group a canonical a full hash would not.
o="$WORK/order"
mkdir -p "$o/sub"
body 65537 >"$o/sub/old"
cp -c "$o/sub/old" "$o/b"
cp -c "$o/sub/old" "$o/a"
fclones group --no-ignore --hidden --min 1 --format json "$o" >"$WORK/report" 2>/dev/null
listed=$(group_files "$WORK/report" 0 | awk '{ printf "%s\"%s\"", (NR > 1 ? ", " : ""), $0 }')
prefilter --scope "$o" --min 1
assert_eq "walk: a set is offered and kept in the order fclones lists a group" "$(shared)" \
    "{\"withheld\": 2, \"groups\": [{\"file_len\": 65537, \"files\": [$listed]}]}"

# Each of these has a clone, and must still be hashed. One real set keeps the
# scope split, so the cases are offered on their own.
c="$WORK/cases"
mkdir -p "$c/ex" "$c/odd/nl
name" "$c/locked"
body 65536 >"$WORK/body"
{
    cat "$WORK/body"
    printf 1
} >"$c/set1"
cp -c "$c/set1" "$c/set2"
printf tiny >"$c/small"
cp -c "$c/small" "$c/small2"
cat "$WORK/body" >"$c/hard"
cp -c "$c/hard" "$c/hard2"
ln "$c/hard2" "$c/hard3"
body 4096 >"$c/keep"
cp -c "$c/keep" "$c/ex/keep2"
{
    cat "$WORK/body"
    printf n
} >"$c/odd/nl
name/n"
cp -c "$c/odd/nl
name/n" "$c/odd/nl
name/n2"
{
    cat "$WORK/body"
    printf o
} >"$c/odd/o"
cp -c "$c/odd/o" "$c/odd/o2"
printf l >"$c/locked/l"
chmod 0 "$c/locked"
prefilter --scope "$c" --min 100 --exclude '**/ex/**'
chmod 700 "$c/locked"
assert_eq "walk: only the control set is withheld" "$rc:$(shared)" \
    "0:{\"withheld\": 1, \"groups\": [{\"file_len\": 65537, \"files\": [\"$c/set1\", \"$c/set2\"]}]}"
assert_true "walk: a clone below --min is hashed" in_reach "$c/small" "$c/small2"
assert_true "walk: a hard-linked clone is hashed" in_reach "$c/hard" "$c/hard2" "$c/hard3"
assert_true "walk: a pruned exclude is not offered" not_offered "$c/ex"
assert_true "walk: a clone whose twin is excluded is hashed" in_reach "$c/keep"
assert_true "walk: a directory holding a name stdin cannot carry goes to fclones whole" \
    offered_whole "$c/odd"
assert_true "walk: an unreadable directory goes to fclones, which reports it" is_offered "$c/locked"

# An entry the listing returns without its type: the walk cannot tell what
# fclones would make of it, a symlink it would follow if given it by path,
# say, so its directory is not recorded and goes to fclones whole, the clone
# set inside it included. The listing library clears the entry's type in the
# real listing. A clone set beside the directory keeps the scope split, and
# the one inside would split the directory, so a walk that recorded it would
# offer its files by name and leave the entry out.
u="$WORK/untyped"
mkdir -p "$u/dir" "$WORK/untyped-state"
body 65536 >"$u/s1"
cp -c "$u/s1" "$u/s2"
body 65537 >"$u/dir/c1"
cp -c "$u/dir/c1" "$u/dir/c2"
printf u >"$u/dir/entry"
echo entry >"$WORK/untyped-state/unknown-type"
rm -f "$OFFERED" "$SHARED"
rc=0
DYLD_INSERT_LIBRARIES="$BUILT/listing.dylib" INJECT_STATE="$WORK/untyped-state" \
    "$ENGINE" prefilter --scope "$u" --min 1 --shared-out "$SHARED" >"$OFFERED" 2>/dev/null || rc=$?
assert_eq "walk: an entry listed without its type keeps its directory's clone set from being withheld" \
    "$rc:$(shared)" \
    "0:{\"withheld\": 1, \"groups\": [{\"file_len\": 65536, \"files\": [\"$u/s1\", \"$u/s2\"]}]}"
assert_true "walk: a directory holding an entry listed without its type goes to fclones whole" \
    offered_whole "$u/dir"

# A compressed clone set is hashed: decmpfs keeps the bytes outside the data
# stream the clone id names. A control set keeps the scope split. The pair
# must report a clone count of 2 or more, as many compressed files do not, so
# that only the compression check stands between it and being withheld: each
# compressed file compressed.sh finds is tried in turn, since some
# installers' files clone with a clone count and some do not.
# shellcheck source=test/compressed.sh
. "$(dirname "$0")/compressed.sh"
z="$WORK/compressed"
mkdir -p "$z"
# compressed_pair SOURCE: $z/z and $z/z2 are clones of SOURCE, both
# compressed, reporting one clone id with a clone count of 2 or more, so the
# compression check is all that keeps them from being withheld.
compressed_pair() {
    rm -f "$z/z" "$z/z2"
    cp -c "$1" "$z/z" 2>/dev/null && cp -c "$z/z" "$z/z2" && compressed "$z/z" \
        && compressed "$z/z2" && same_stream "$z/z" "$z/z2" || return 1
    _count=$(field "$z/z" 7)
    case "$_count" in
        "" | *[!0-9]*) return 1 ;;
        *) [ "$_count" -ge 2 ] ;;
    esac
}
compressed_files "$z" >"$WORK/compressed-files"
pair=""
while [ -z "$pair" ] && IFS= read -r found <&3; do
    if compressed_pair "$found"; then
        pair=yes
    fi
done 3<"$WORK/compressed-files"
if [ -n "$pair" ]; then
    body 65536 >"$z/ctl"
    cp -c "$z/ctl" "$z/ctl2"
    prefilter --scope "$z" --min 1
    assert_eq "walk: a compressed clone set is not withheld" "$(shared)" \
        "{\"withheld\": 1, \"groups\": [{\"file_len\": 65536, \"files\": [\"$z/ctl\", \"$z/ctl2\"]}]}"
    assert_true "walk: a compressed clone set is hashed" in_reach "$z/z" "$z/z2"
else
    rm -f "$z/z" "$z/z2"
    pass "walk: a compressed clone set is hashed (no compressed file with a clone count here; skipped)"
fi

# ---- several scopes ----
m="$WORK/multi"
mkdir -p "$m/a/sub" "$m/b" "$m/outside" "$m/ab"
body 65536 >"$m/a/shared"
cp -c "$m/a/shared" "$m/b/shared"
printf other >"$m/b/other"
prefilter --scope "$m/a" --scope "$m/b" --min 1
assert_eq "multi-scope: a cross-scope clone pair forms one set" "$rc:$(shared)" \
    "0:{\"withheld\": 1, \"groups\": [{\"file_len\": 65536, \"files\": [\"$m/a/shared\", \"$m/b/shared\"]}]}"
assert_true "multi-scope: a scope with nothing withheld is offered whole" \
    is_offered "$m/a" "$m/b/other"
assert_true "multi-scope: the withheld clone in the second scope is not offered" \
    not_offered "$m/b/shared"
assert_true "multi-scope: the scope holding it is split" not_line "$m/b"
# A file with a clone count of 2 from a clone outside the scopes must not pair
# with itself when one scope is given under several spellings.
body 65536 >"$m/a/sub/solo"
cp -c "$m/a/sub/solo" "$m/outside/twin"
prefilter --scope "$m/a" --scope "$m/a" --scope "$m/a/" --min 1
assert_eq "multi-scope: one scope given three times does not pair a file with itself" \
    "$rc:$(offered):$(shared)" "0::$NONE"
prefilter --scope "$m/a" --min 1 --scope /dev
assert_eq "multi-scope: scopes on different volumes are refused" "$rc:$err" \
    "3:prefilter: scopes are on different volumes; hashing every file"

# Scopes that are one directory, or one inside another, under any spelling,
# go to the plain scan, which gives fclones each as its own root. Walked by
# the prefilter, an inner scope behind an unlistable directory would never be
# scanned, and a directory under two spellings would record each file twice,
# so a file would form a clone set with itself. A case variant exists only
# where the volume is case-insensitive, which is where that risk is; a
# firmlink path to the scratch directory exists on every supported Mac.
ln -s "$m/a" "$m/link"
overlap() { # overlap LABEL FIRST SECOND: the two scopes are refused as overlapping
    prefilter --scope "$2" --scope "$3" --min 1
    assert_eq "multi-scope: $1 is refused" "$rc:$err" \
        "3:prefilter: scopes $2 and $3 overlap; hashing every file"
}
overlap "a scope inside an earlier one" "$m/a" "$m/a/sub"
overlap "a scope holding an earlier one" "$m/a/sub" "$m/a"
overlap "a scope reached through a symlink, inside another" "$m/a" "$m/link/sub"
if [ -d "$m/A" ]; then
    overlap "a case variant of a scope" "$m/a" "$m/A"
    overlap "a case variant inside a scope" "$m/a" "$m/A/sub"
else
    pass "multi-scope: case variants need a volume that ignores case (skipped)"
fi
if [ -d "/System/Volumes/Data$m" ]; then
    overlap "a firmlink path inside a scope" "$m/a" "/System/Volumes/Data$m/a/sub"
else
    pass "multi-scope: no firmlink path to the scratch directory (skipped)"
fi
# A scope written through a symlink inside another scope's text is not inside
# it: here a/out leads to elsewhere, so a/out/c is its own directory, and its
# files are walked and can form a set with a's.
mkdir -p "$m/elsewhere/c" "$m/x"
ln -s "$m/elsewhere" "$m/x/out"
body 65536 >"$m/x/y"
cp -c "$m/x/y" "$m/elsewhere/c/z"
prefilter --scope "$m/x" --scope "$m/x/out/c" --min 1
assert_eq "multi-scope: a scope through a symlink inside another's text is walked" "$rc:$(shared)" \
    "0:{\"withheld\": 1, \"groups\": [{\"file_len\": 65536, \"files\": [\"$m/x/y\", \"$m/x/out/c/z\"]}]}"
for accepted in "one scope:$m/a" "the same text twice:$m/a $m/a" "a trailing slash:$m/a $m/a/" \
    "a sibling whose name extends another's:$m/a $m/ab"; do
    set --
    for s in ${accepted#*:}; do set -- "$@" --scope "$s"; done
    prefilter "$@" --min 1
    assert_eq "multi-scope: ${accepted%%:*} is accepted" "$rc:$err" "0:"
done

# ---- the --exclude approximations, against fclones itself ----
# A file fclones would drop for an --exclude must never be withheld: the apply
# would add it back to a group the user excluded it from. And a directory the
# walk prunes must hold nothing fclones keeps, or that file would be neither
# hashed nor withheld. Every file here is a clone of one file, so every file
# the walk does not flag or prune joins one set behind g/0, which is offered,
# and the rest of the set is withheld. a/k, Library/k and p/k are withheld,
# so the directories holding the pruned ones are split, and a directory pruned
# there is one fclones is not given. Each pattern's literal text needs more
# than the scratch directory's random name can hold (a '/' or a long run), so
# the name never flags g/0: '**/\[x\]/**' needs only "/", "x" and "/", and
# would flag every file whenever the name held an x.
g="$WORK/globs"
mkdir -p "$g"
awk 'BEGIN { for (i = 0; i < 10; i++) print "same" }' >"$WORK/seed"
set -- 0 a/k Library/k p/k a/target/x a/targetx/y a/b/target "Library/Mobile Documents/z" "Library/Mobile DocumentsX/z" \
    p/foo.photoslibrary/w p/foophotoslibrary/w .Trash/v u plain/t plain/sub/s "q[x]/r" brace/ab/c \
    brace/ad/c deep/one/two/three
for r in "$@"; do
    mkdir -p "$(dirname "$g/$r")"
    cp -c "$WORK/seed" "$g/$r"
done
for r in "$@"; do printf '%s\n' "$g/$r"; done | sort >"$WORK/all"
# kept GLOB...: the files of $WORK/all fclones keeps with these excludes, sorted.
kept() {
    for _e; do
        set -- "$@" --exclude "$_e"
        shift
    done
    (cd "$g" && fclones group --stdin --no-ignore --hidden --min 1 --format json "$@" \
        <"$WORK/all" >"$WORK/report" 2>/dev/null)
    group_files "$WORK/report" 0 | sort
}
# dropped: the files of $WORK/all not in $WORK/kept.
dropped() { comm -23 "$WORK/all" "$WORK/kept"; }
set -- '**/target/**' '**/Library/Mobile Documents/**' '**/*.photoslibrary/**' '**/.Trash/**' \
    'plain/*' '**/q\[x\]/**' '**/brace/a{b,c}/**' '**/one/*/three' '*.nothing'
kept "$@" >"$WORK/kept"
for e; do
    set -- "$@" --exclude "$e"
    shift
done
prefilter --scope "$g" --min 1 "$@"
dropped >"$WORK/dropped"
assert_true "globs: fclones keeps some and drops some" test -s "$WORK/kept" -a -s "$WORK/dropped"
assert_eq "globs: the set is led by the file every pattern keeps" \
    "$(plutil -extract groups.0.files.0 raw -o - "$SHARED")" "$g/0"
withheld >"$WORK/withheld"
assert_eq "globs: no file fclones drops is withheld" "$(comm -12 "$WORK/withheld" "$WORK/dropped")" ""
assert_eq "globs: every file fclones keeps is hashed or withheld" \
    "$( (reach && withheld) | sort | comm -13 - "$WORK/kept")" ""
for pruned in "$g/a/target" "$g/Library/Mobile Documents" "$g/p/foo.photoslibrary" "$g/.Trash"; do
    assert_true "globs: the default exclude ${pruned#"$g"/} is pruned" not_offered "$pruned"
done
# fclones also reads extended groups and nested braces, which the walk's
# reading of a pattern takes for literal text. Each is refused, sending the
# run to the plain walk. fclones keeps some files and drops some for each, so
# each pattern is one the walk would have had to read the way fclones does.
for glob in '**/@(target|brace)/**' '**/+(target|brace)/**' '**/?(a)target/**' \
    '**/{target,{brace,q}}/**'; do
    kept "$glob" >"$WORK/kept"
    dropped >"$WORK/dropped"
    assert_true "globs: fclones keeps some and drops some for $glob" \
        test -s "$WORK/kept" -a -s "$WORK/dropped"
    prefilter --scope "$g" --min 1 --exclude "$glob"
    assert_eq "globs: $glob is refused" "$rc:$err" \
        "3:prefilter: cannot read --exclude '$glob' the way fclones does; hashing every file"
done

# ---- what the prefilter declines to run on, leaving the scan to the plain walk ----
k="$WORK/check"
mkdir -p "$k"
prefilter --scope "$k" --min 1 --exclude '**/target/**' --exclude 'plain/*' --exclude '**/\[x\]/**' \
    --exclude '**/brace/a{b,c}/**'
assert_eq "check: a plain scope and the excludes it reads are accepted" "$rc:$err:$(shared)" "0::$NONE"
prefilter --scope "$k" --min 1Q
assert_eq "check: an unreadable --min is refused" "$rc:$err" \
    "3:prefilter: cannot read --min '1Q'; hashing every file"
prefilter --scope "$k" --min x
assert_eq "check: a --min without a number is refused" "$rc:$err" \
    "3:prefilter: cannot read --min 'x'; hashing every file"
# A scope holding a newline would reach fclones' stdin as two paths, and the
# second could name a tree outside the scope.
mkdir "$WORK/check
scope"
prefilter --scope "$WORK/check
scope" --min 1
assert_eq "check: a scope a line of stdin cannot carry is refused" "$rc:$err" \
    "3:prefilter: cannot give fclones the scope '$WORK/check\\nscope' on stdin; hashing every file"
prefilter --scope "$k/missing" --min 1
assert_eq "check: a scope that cannot be listed is refused" "$rc:$err" \
    "3:prefilter: cannot list $k/missing: No such file or directory; hashing every file"
# A name in a message is escaped where it holds a character that is not
# printable, so it cannot reach a terminal raw or forge a line in a log.
prefilter --scope "$k/miss$(printf '\033')ing" --min 1
assert_eq "check: a control character in a scope's name is escaped in the reason" "$rc:$err" \
    "3:prefilter: cannot list $k/miss\\x1bing: No such file or directory; hashing every file"

# ---- --min, end to end ----
# A size admitted here must be one fclones admits too, or a withheld file
# would be one fclones never hashed: a unit's binary value, the larger, is
# taken for one letter. Each value is run through fclones over the same
# pairs as well, and no withheld file may be one it leaves out. Each pair
# sits in its own directory, so the sets come out in the order the
# directories are walked.
s="$WORK/sizes"
for size in 99999 100000 1048575 1048576; do
    mkdir -p "$s/$size"
    body "$size" >"$s/$size/a"
    cp -c "$s/$size/a" "$s/$size/b"
done
# lens: each shared set's file_len, sorted.
lens() { grep -o '"file_len": [0-9]*' "$SHARED" | cut -d ' ' -f 2 | sort -n | tr '\n' ' '; }
for min in "100000:100000 1048575 1048576 " "1M:1048576 " "1MiB:1048576 " "1mb:1048575 1048576 " \
    "1048577:"; do
    prefilter --scope "$s" --min "${min%%:*}"
    assert_eq "min: --min '${min%%:*}' withholds sets of these sizes" "$rc:$(lens)" "0:${min#*:}"
    fclones group --no-ignore --hidden --min "${min%%:*}" --format json "$s" >"$WORK/report" \
        2>/dev/null
    group_files "$WORK/report" 0 | sort >"$WORK/kept"
    assert_eq "min: --min '${min%%:*}' withholds no file fclones leaves out" \
        "$(withheld | comm -23 - "$WORK/kept")" ""
done
# Digits and then a unit, and nothing else: whitespace anywhere is not read,
# and a value not read sends the run to the plain walk, the safe side.
for min in " 1M" "1 M" "1M " "1 0"; do
    prefilter --scope "$s" --min "$min"
    assert_eq "min: --min '$min' is not read" "$rc:$err" \
        "3:prefilter: cannot read --min '$min'; hashing every file"
done

# ---- usage ----
rc=0
err=$("$ENGINE" prefilter --min 1 --shared-out "$SHARED" 2>&1) || rc=$?
assert_eq "usage: no --scope is a usage error" "$rc" "2"
# Checked before anything else: a scope that cannot be listed is not reported.
rc=0
err=$("$ENGINE" prefilter --scope "$k/missing" --min 1 2>&1) || rc=$?
assert_eq "usage: no --shared-out is a usage error, before any scope is examined" "$rc:$err" \
    "2:usage: apfs-dedupe-engine prefilter --scope DIR [--scope DIR]... --min SIZE [--exclude GLOB]... --shared-out FILE"

# ---- the pool ----

# The pool's threads list directories ahead of the walk, and the walk takes
# the listings in the order it queued the directories (walk.c), so it
# records the candidates in the order one thread does, and that order
# decides the order of the sets. Here each set has a file in two
# neighbouring directories, and every fourth directory holds enough other
# entries to list slower than the rest, so listings finish out of order;
# what fclones is given and the shared file must be the one thread's, which
# files.dylib gives by refusing the engine threads. A walk that visited
# directories in the order their listings finished would list the sets in
# another order. Such a walk failed every one of twenty runs with sixteen
# directories here, and four in five with eight. There are more directories
# than the listing runs ahead by (LIST_AHEAD in walk.c) on purpose, so the
# ring wraps and a slot left marked done hands the walk a stale listing.
p="$WORK/pool-order"
k=0
while [ "$k" -lt 80 ]; do
    mkdir -p "$p/dir$k"
    if [ $((k % 4)) -eq 0 ]; then
        seq -f "$p/dir$k/other%g" 1 200 | xargs touch
    fi
    k=$((k + 1))
done
k=0
while [ "$k" -lt 80 ]; do
    body 4096 >"$p/dir$k/set$k"
    cp -c "$p/dir$k/set$k" "$p/dir$(((k + 1) % 80))/clone$k"
    k=$((k + 1))
done
# Both runs end by the bound (inject.h), sysctl.dylib loaded for it alone:
# this is the one case whose listing ring wraps, so a walk that hung only
# then would otherwise hang the suite here, before the bounded cases below.
mkdir -p "$WORK/bound"
echo 60 >"$WORK/bound/alarm"
rm -f "$OFFERED" "$SHARED"
rc=0
DYLD_INSERT_LIBRARIES="$BUILT/sysctl.dylib" INJECT_STATE="$WORK/bound" "$ENGINE" prefilter \
    --scope "$p" --min 1 --shared-out "$SHARED" >"$OFFERED" 2>/dev/null || rc=$?
one_rc=0
DYLD_INSERT_LIBRARIES="$BUILT/files.dylib" INJECT_STATE="$WORK/bound" "$ENGINE" prefilter \
    --scope "$p" --min 1 --shared-out "$WORK/one.shared" >"$WORK/one.offered" 2>/dev/null || one_rc=$?
assert_eq "pool: what fclones is given and the shared file are the one thread's, whatever order listings finish in" \
    "$rc:$(cmp -s "$OFFERED" "$WORK/one.offered" && echo same):$(cmp -s "$SHARED" "$WORK/one.shared" && echo same):$(sed -n 's/^{"withheld": \([0-9]*\),.*/\1/p' "$SHARED")" \
    "$one_rc:same:same:80"

# The same tree, with the main thread's listing of each directory under the
# scope waiting until a thread of the pool has listed one
# (test/inject/threads.c): a walk whose pool threads took no item would
# pass every other case here, and here the bound ends it. The scope itself
# is not held: it is listed once on the main thread before the walk, and
# the walk starts with it alone, which leaves the threads nothing else to
# take.
mkdir -p "$WORK/held"
echo 60 >"$WORK/held/alarm"
find "$p" -mindepth 1 -type d >"$WORK/held/hold-main"
rc=0
DYLD_INSERT_LIBRARIES="$BUILT/threads.dylib" INJECT_STATE="$WORK/held" "$ENGINE" prefilter \
    --scope "$p" --min 1 --shared-out "$WORK/held.shared" >/dev/null 2>&1 || rc=$?
assert_eq "pool: the pool's threads list directories" \
    "$rc:$(cmp -s "$WORK/one.shared" "$WORK/held.shared" && echo same)" "0:same"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
