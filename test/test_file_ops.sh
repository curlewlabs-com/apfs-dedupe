#!/bin/sh
# The file operations an apply's swap is made of (src/file_ops.c and the
# descriptor check in src/protect.c), through test/helpers/fileops, on real
# files: what each one does, what it refuses, and the failure it reports.
#
# A swap displaces a user's file, so these guard what makes it safe to: no
# step follows a symlink an attacker could swap into the path, the clone takes
# every piece of the duplicate's metadata, the exchange is the one atomic
# step, and the byte compare sees any difference. The failure texts are in
# the form src/failure.c writes, which the skip lines print.
#
# Run by test/test.sh: sh test/test_file_ops.sh BUILT, the directory holding
# the built test helpers.
set -eu

BUILT=$1
OPS="$(cd "$BUILT" && pwd)/fileops"
WORK=$(mktemp -d /private/tmp/apfsdedupe-fileops.XXXXXX)
# shellcheck disable=SC2329  # invoked indirectly via the trap below
cleanup() {
    chflags -R nouchg "$WORK" 2>/dev/null || true
    chmod -R -N "$WORK" 2>/dev/null || true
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
dev_ino() { stat -f '%d %i' "$1"; }

d="$WORK/d"
mkdir -p "$d/real/sub" "$d/plain"
printf 'x' >"$d/real/sub/f"
ln -s real "$d/link"

# ---- the parent directory ----

# The parent is opened refusing a symlink in any component: one an attacker
# swapped in would hand the apply a directory it never meant to touch.
assert_eq "parent: opens the file's directory" "$("$OPS" parent "$d/real/sub/f")" \
    "ok $(dev_ino "$d/real/sub")"
assert_eq "parent: refuses a symlinked component, naming the parent" \
    "$("$OPS" parent "$d/link/sub/f")" \
    "fail [Errno 62] Too many levels of symbolic links: '$d/link/sub'"
# The parent is the one src/file_ops.h describes, which the skip line names.
assert_eq "parent: of a bare name is the current directory" \
    "$(cd "$d/plain" && "$OPS" parent f)" "ok $(dev_ino "$d/plain")"
assert_eq "parent: drops the slashes before the name" \
    "$(cd "$d" && "$OPS" parent real//sub///f)" "ok $(dev_ino "$d/real/sub")"
assert_eq "parent: of a name in the root is the root" "$("$OPS" parent /f)" "ok $(dev_ino /)"
assert_eq "parent: one that is missing is named as dirname gives it" \
    "$(cd "$d" && "$OPS" parent no//such/f)" \
    "fail [Errno 2] No such file or directory: 'no//such'"

# ---- a name in a directory ----

ln -s sub/f "$d/real/flink"
assert_eq "open: a name in the directory" "$("$OPS" open "$d/real/sub" f)" "ok"
assert_eq "open: refuses a symlink at the name, naming it" "$("$OPS" open "$d/real" flink)" \
    "fail [Errno 62] Too many levels of symbolic links: 'flink'"

# ---- the clone ----

c="$WORK/c"
mkdir -p "$c/src/in" "$c/work"
printf 'canonical bytes' >"$c/src/in/canonical"
ln -s src "$c/srclink"
ln -s in/canonical "$c/src/final"
assert_eq "clone: makes the clone in the work directory" \
    "$("$OPS" clone "$c/src/in/canonical" "$c/work" t1)|$(cat "$c/work/t1")|$("$OPS" shares "$c/src/in/canonical" "$c/work/t1")" \
    "ok|canonical bytes|ok shares"
# A symlink anywhere in the source path would let whoever owns a component
# redirect the read onto any file on the volume. The canonical's open refuses
# it, naming the path, and the clone is made only from that open.
assert_eq "clone: refuses a symlinked component of the source" \
    "$("$OPS" clone "$c/srclink/in/canonical" "$c/work" t2)|$(find "$c/work" -name t2 | wc -l | tr -d ' ')" \
    "fail [Errno 62] Too many levels of symbolic links: '$c/srclink/in/canonical'|0"
assert_eq "clone: refuses a source that is a symlink" \
    "$("$OPS" clone "$c/src/final" "$c/work" t3)|$(find "$c/work" -name t3 | wc -l | tr -d ' ')" \
    "fail [Errno 62] Too many levels of symbolic links: '$c/src/final'|0"
assert_eq "clone: never replaces a name already there" \
    "$("$OPS" clone "$c/src/in/canonical" "$c/work" t1)" "fail [Errno 17] File exists"

# ---- the metadata ----

m="$WORK/m"
mkdir "$m"
printf 'same' >"$m/dup"
printf 'same' >"$m/clone"
chmod 640 "$m/dup"
xattr -w user.note DUPVAL "$m/dup"
chmod +a "everyone allow read" "$m/dup"
chflags hidden "$m/dup"
# The earlier time, set first, becomes the creation time: a modification
# time earlier than the creation time moves the creation time back to it.
touch -t 199901010102.03 "$m/dup"
touch -t 200001020304.05 "$m/dup"
# The clone takes the duplicate's place, so everything about the duplicate
# but its bytes must come with it, the creation time included, which the copy
# itself does not carry.
# shellcheck disable=SC2012  # ls -le is what shows an ACL
assert_eq "metadata: copied whole" \
    "$("$OPS" metadata "$m/dup" "$m/clone")|$(stat -f '%Sp %u %g %f %m %B' "$m/clone")|$(xattr -p user.note "$m/clone")|$(ls -le "$m/clone" | sed -n 2p)" \
    "ok|$(stat -f '%Sp %u %g %f %m %B' "$m/dup")|DUPVAL| 0: group:everyone allow read"
# An ACL entry copied onto the clone that denies changing its attributes
# then refuses the creation time; the caller must learn that apart from
# another failure, since it is a protection, not a fault.
printf 'x' >"$m/denies"
printf 'x' >"$m/denied"
chmod +a "everyone deny writeattr" "$m/denies"
assert_eq "metadata: a creation time refused by a copied ACL says so" \
    "$("$OPS" metadata "$m/denies" "$m/denied")" \
    "times denied fail [Errno 13] cannot set the creation time: Permission denied"

# ---- the exchange ----

x="$WORK/x"
mkdir -p "$x/a" "$x/b"
printf 'A' >"$x/a/one"
printf 'B' >"$x/b/two"
one=$(stat -f '%i' "$x/a/one")
two=$(stat -f '%i' "$x/b/two")
assert_eq "exchange: the two names swap their files" \
    "$("$OPS" exchange "$x/a" one "$x/b" two)|$(stat -f '%i' "$x/a/one") $(cat "$x/a/one")|$(stat -f '%i' "$x/b/two") $(cat "$x/b/two")" \
    "ok|$two B|$one A"
assert_eq "exchange: a missing name changes nothing" \
    "$("$OPS" exchange "$x/a" none "$x/b" two)|$(cat "$x/b/two")" \
    "fail [Errno 2] No such file or directory|A"

# ---- the byte compare ----

s="$WORK/s"
mkdir "$s"
head -c 3000000 /dev/zero >"$s/big"
cp "$s/big" "$s/big-same"
cp "$s/big" "$s/big-last"
printf 'x' | dd of="$s/big-last" bs=1 seek=2999999 conv=notrunc 2>/dev/null
printf 'abc' >"$s/small"
printf 'abd' >"$s/small-other"
printf 'abcd' >"$s/longer"
: >"$s/empty"
: >"$s/empty2"
# A difference anywhere, the last byte of a file past several reads
# included, must be seen: the compare is what keeps a changed file in place.
assert_eq "same: identical files past several reads" "$("$OPS" same "$s/big" "$s/big-same")" "ok same"
assert_eq "same: a difference in the last byte" "$("$OPS" same "$s/big" "$s/big-last")" "ok different"
assert_eq "same: a difference of one byte in a small file" \
    "$("$OPS" same "$s/small" "$s/small-other")" "ok different"
assert_eq "same: different sizes" "$("$OPS" same "$s/small" "$s/longer")" "ok different"
assert_eq "same: two empty files" "$("$OPS" same "$s/empty" "$s/empty2")" "ok same"

# ---- the id ----

i="$WORK/i"
mkdir "$i"
printf 'abc' >"$i/f"
touch -t 202001020304.05 "$i/f"
ln -s f "$i/l"
assert_eq "id: inode, modification time and size" "$("$OPS" id "$i" f)" \
    "ok $(stat -f '%i %m' "$i/f").000000000 3"
assert_eq "id: a symlink is not followed" "$("$OPS" id "$i" l | cut -d' ' -f2)" \
    "$(stat -f '%i' "$i/l")"
assert_eq "id: a missing name is absent, not a failure" "$("$OPS" id "$i" none)" "ok absent"
assert_eq "id: a name that cannot be looked up fails, naming it" "$("$OPS" id "$i" f/x)" \
    "fail [Errno 20] Not a directory: 'f/x'"

# ---- protection, on the file the clone takes its metadata from ----

p="$WORK/p"
mkdir "$p"
printf 'x' >"$p/plain"
printf 'x' >"$p/locked"
printf 'x' >"$p/denied"
printf 'x' >"$p/allowed"
chflags uchg "$p/locked"
chmod +a "everyone allow read" "$p/denied"
chmod +a "everyone deny delete" "$p/denied"
chmod +a "everyone allow read" "$p/allowed"
assert_eq "protection: none" "$("$OPS" protection "$p/plain")" "ok none"
assert_eq "protection: an immutable file" "$("$OPS" protection "$p/locked")" \
    "ok immutable or undeletable"
assert_eq "protection: a deny-delete entry behind an allow entry" "$("$OPS" protection "$p/denied")" \
    "ok an ACL entry denies deleting it"
assert_eq "protection: an ACL with no deny-delete entry" "$("$OPS" protection "$p/allowed")" "ok none"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
