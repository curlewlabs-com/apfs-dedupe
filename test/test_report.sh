#!/bin/sh
# How the engine's reader takes the apply's input: fclones' JSON report and
# the prefilter's shared-groups file, through test/helpers/groups.c, which is
# built from the engine's own reader and writer with the sanitizers.
#
# A path the engine misreads is a path it would clone over, so these cases
# guard that every name comes back as the bytes fclones and the prefilter
# named, that the prefilter's withheld files join the groups they belong to,
# and that input neither of them writes is refused in one line rather than
# read as something else.
#
# Run by test/test.sh: sh test/test_report.sh HELPER, the built groups helper.
set -eu

HELPER=$1
WORK=$(mktemp -d /private/tmp/apfsdedupe-report.XXXXXX)
# As in test/test.sh, a run that stopped short, at an unset variable or a
# signal, exits nonzero after its cleanup.
RUN_COMPLETE=0
# shellcheck disable=SC2154  # the trap body assigns _trap_rc before it reads it
trap '_trap_rc=$?; [ "$RUN_COMPLETE" = 1 ] || [ "$_trap_rc" -ne 0 ] || _trap_rc=1; rm -rf "$WORK"; exit "$_trap_rc"' EXIT INT TERM

FAILED=0
pass() { printf 'PASS: %s\n' "$1"; }
fail() {
    printf 'FAIL: %s\n' "$1"
    FAILED=1
}
assert_eq() { # assert_eq LABEL ACTUAL EXPECTED
    if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

PARSE="error: could not parse fclones JSON report:"

# report_error LABEL JSON REASON: the report JSON is refused with REASON.
report_error() {
    rc=0
    err=$(printf '%s' "$2" | "$HELPER" 2>&1 >/dev/null) || rc=$?
    assert_eq "report: $1" "$rc:$err" "1:$PARSE $3"
}

# report_reads LABEL JSON OUTPUT: the report JSON is read, and its groups written as OUTPUT.
report_reads() {
    rc=0
    out=$(printf '%s' "$2" | "$HELPER" 2>&1) || rc=$?
    assert_eq "report: $1" "$rc:$out" "0:$3"
}

# ---- one case for each kind of malformed report ----
report_error "an empty report is refused" '' "unexpected end of input at byte 0"
report_error "a report that is not an object is refused" '[]' "expected an object at byte 0"
report_error "a byte order mark is refused" "$(printf '\357\273\277{}')" "expected an object at byte 0"
report_error "groups that are not an array are refused" '{"groups": {}}' "expected an array at byte 11"
report_error "a group that is not an object is refused" '{"groups": [[]]}' "expected an object at byte 12"
report_error "a path that is not a string is refused" '{"groups": [{"files": [1]}]}' \
    "expected a string at byte 23"
report_error "a name without a colon is refused" '{"groups" []}' "expected ':' at byte 10"
report_error "a missing comma between members is refused" '{"groups": [] "x": 1}' \
    "expected ',' or '}' at byte 14"
report_error "a missing comma between items is refused" '{"groups": [{"files": ["a" "b"]}]}' \
    "expected ',' or ']' at byte 27"
report_error "a member name that is not a string is refused" '{1: 2}' "expected a string at byte 1"
report_error "a trailing comma is refused" '{"groups": [],}' "expected a string at byte 14"
report_error "a misspelt literal is refused" '{"x": tru}' "expected a value at byte 6"
# Some JSON readers take NaN and Infinity; fclones never writes them.
report_error "NaN is refused" '{"x": NaN}' "expected a value at byte 6"
report_error "a number with nothing after its point is refused" '{"x": 1.}' "invalid number at byte 8"
report_error "a number with a leading zero is refused" '{"x": 01}' "expected ',' or '}' at byte 7"
report_error "an unknown escape is refused" '{"x": "\q"}' "invalid escape at byte 7"
report_error "a \\u escape with a non-hex digit is refused" '{"x": "\u12G4"}' \
    "invalid \\u escape at byte 7"
# A surrogate outside U+DC80..U+DCFF is no byte of a name, so it names no file.
report_error "a lone high surrogate is refused" '{"x": "\ud800"}' "unpaired surrogate at byte 7"
report_error "a lone low surrogate below U+DC80 is refused" '{"x": "\udc7f"}' \
    "unpaired surrogate at byte 7"
report_error "a raw control character in a string is refused" "$(printf '{"x": "a\tb"}')" \
    "control character in a string at byte 8"
report_error "a byte that is not UTF-8 is refused" "$(printf '{"x": "\377"}')" "invalid UTF-8 at byte 7"
report_error "an overlong UTF-8 form is refused" "$(printf '{"x": "\300\200"}')" \
    "invalid UTF-8 at byte 7"
report_error "a UTF-8 encoded surrogate is refused" "$(printf '{"x": "\355\240\200"}')" \
    "invalid UTF-8 at byte 7"
report_error "an unterminated string is refused" '{"x": "abc' "unexpected end of input at byte 10"
report_error "data after the report is refused" '{}{}' "unexpected data after the end at byte 2"
report_error "a member the engine reads, given twice, is refused" '{"groups": [], "groups": []}' \
    "duplicate member at byte 15"
# Every member it reads is refused when given twice, at whatever depth: the
# first or the last would each be a guess at which one fclones meant.
report_error "a group's files given twice are refused" '{"groups": [{"files": [], "files": []}]}' \
    "duplicate member at byte 26"
report_error "a group's size given twice is refused" '{"groups": [{"file_len": 1, "file_len": 1}]}' \
    "duplicate member at byte 28"
report_error "a header given twice is refused" '{"header": {}, "header": {}}' "duplicate member at byte 15"
report_error "stats given twice are refused" '{"header": {"stats": {}, "stats": {}}}' \
    "duplicate member at byte 25"
report_error "a redundant size given twice is refused" \
    '{"header": {"stats": {"redundant_file_size": 1, "redundant_file_size": 1}}}' \
    "duplicate member at byte 48"
report_error "a redundant count given twice is refused" \
    '{"header": {"stats": {"redundant_file_count": 1, "redundant_file_count": 1}}}' \
    "duplicate member at byte 49"
report_error "a malformed member a group does not use is refused" '{"groups": [{"x": tru}]}' \
    "expected a value at byte 18"
report_error "a malformed name inside a skipped object is refused" '{"x": {1: 2}}' \
    "expected a string at byte 7"
report_error "a skipped value that starts like no value is refused" '{"x": +1}' \
    "expected a value at byte 6"
report_error "a size given as a literal is refused" '{"header": {"stats": {"redundant_file_size": true}}}' \
    "expected a number at byte 45"
report_error "a size that is a malformed number is refused" '{"header": {"stats": {"redundant_file_size": -}}}' \
    "invalid number at byte 46"
report_error "a size with a capital exponent is refused" '{"header": {"stats": {"redundant_file_size": 1E3}}}' \
    "expected a whole number at byte 45"
# A high surrogate followed by an escape that is not a low one stands alone,
# and the escape after it is read on its own.
report_error "a high surrogate before an escape that is not a low surrogate is refused" \
    '{"x": "\ud800\u0041"}' "unpaired surrogate at byte 7"
report_error "a high surrogate before another escape is refused" '{"x": "\ud800\n"}' \
    "unpaired surrogate at byte 7"
report_error "a high surrogate before an escape past the low surrogates is refused" \
    '{"x": "\ud800\ue000"}' "unpaired surrogate at byte 7"
report_error "a \\u escape with a digit below 0 is refused" '{"x": "\u00/0"}' "invalid \\u escape at byte 7"
report_error "a \\u escape with a letter past f is refused" '{"x": "\u00g0"}' "invalid \\u escape at byte 7"
report_error "a \\u escape with a byte between 9 and A is refused" '{"x": "\u00@0"}' \
    "invalid \\u escape at byte 7"
# The escape table is searched with strchr, which would match the NUL that
# ends it, so a backslash before a raw NUL must still be refused.
rc=0
err=$(printf '{"x": "\\\000"}' | "$HELPER" 2>&1 >/dev/null) || rc=$?
assert_eq "report: a backslash before a raw NUL is refused" "$rc:$err" "1:$PARSE invalid escape at byte 7"
# The edges of UTF-8's three- and four-byte forms: U+0800 is the first
# three-byte one, so E0 below A0 is overlong; F1 to F3 take any continuation,
# and F4 above 8F is past U+10FFFF.
report_error "an overlong three-byte form is refused" "$(printf '{"x": "\340\237\277"}')" \
    "invalid UTF-8 at byte 7"
report_error "a four-byte form past U+10FFFF is refused" "$(printf '{"x": "\364\220\200\200"}')" \
    "invalid UTF-8 at byte 7"
report_error "a negative count is refused" '{"header": {"stats": {"redundant_file_count": -1}}}' \
    "expected a whole number at byte 46"
report_error "a fractional size is refused" '{"header": {"stats": {"redundant_file_size": 1.5}}}' \
    "expected a whole number at byte 45"
report_error "a size with an exponent is refused" '{"header": {"stats": {"redundant_file_size": 1e3}}}' \
    "expected a whole number at byte 45"
report_error "a size past 64 bits is refused" \
    '{"header": {"stats": {"redundant_file_size": 18446744073709551616}}}' \
    "number out of range at byte 45"
report_error "a size given as a string is refused" '{"header": {"stats": {"redundant_file_size": "1"}}}' \
    "expected a number at byte 45"
report_error "a header that is not an object is refused" '{"header": null}' "expected an object at byte 11"
report_error "a group size that is not a number is refused" '{"groups": [{"file_len": "1"}]}' \
    "expected a number at byte 25"
# fclones' own escaping, inside the JSON string: a backslash it never writes
# would otherwise be read as part of the name, which is another file.
report_error "an unknown fclones escape is refused" '{"groups": [{"files": ["a\\qb"]}]}' \
    "invalid fclones path escape at byte 23"
report_error "a backslash ending a path is refused" '{"groups": [{"files": ["a\\"]}]}' \
    "invalid fclones path escape at byte 23"
report_error "a short fclones hex escape is refused" '{"groups": [{"files": ["a\\x4"]}]}' \
    "invalid fclones path escape at byte 23"
report_error "a fclones hex escape without hex digits is refused" \
    '{"groups": [{"files": ["a\\xZZ"]}]}' "invalid fclones path escape at byte 23"
report_error "a fclones hex escape with one hex digit is refused" \
    '{"groups": [{"files": ["a\\x4Z"]}]}' "invalid fclones path escape at byte 23"
# A NUL would end the name a system call reads, so it would act on another file.
report_error "a NUL from fclones' escaping is refused" '{"groups": [{"files": ["a\\x00b"]}]}' \
    "NUL in fclones path at byte 23"
report_error "a NUL from a JSON escape is refused" '{"groups": [{"files": ["a\u0000b"]}]}' \
    "NUL in fclones path at byte 23"

# A hostile report cannot nest deep enough to exhaust the stack.
deep=""
close=""
i=0
while [ "$i" -lt 64 ]; do
    deep="${deep}["
    close="$close]"
    i=$((i + 1))
done
report_reads "nesting 64 deep in a skipped member is read" "{\"x\": $deep$close}" \
    '{"withheld": 0, "groups": []}'
report_error "nesting 65 deep is refused" "{\"x\": [$deep$close]}" "nested too deeply at byte 70"

# ---- what the reader accepts ----
report_reads "members it does not read are skipped, whatever they hold" \
    '{"header": {"version": "0.35.0", "stats": {"group_count": 1, "redundant_file_size": 18446744073709551615, "x": [true, false, null, -0.5e-3, {"y": "\ud83d\ude00"}]}}, "groups": [{"file_hash": "h", "file_len": 5, "files": ["/a", "/b"], "z": {}}], "extra": []}' \
    '{"withheld": 0, "groups": [{"file_len": 5, "files": ["/a", "/b"]}]}'
report_reads "a group without files, or with one, is dropped" \
    '{"groups": [{}, {"files": ["/only"]}, {"files": ["/a", "/b"]}]}' \
    '{"withheld": 0, "groups": [{"file_len": 0, "files": ["/a", "/b"]}]}'
report_reads "a report without groups has none" '{"header": {}}' '{"withheld": 0, "groups": []}'
report_reads "whitespace of every kind between tokens is read" \
    "$(printf '{\t"groups"\r\n:\t[{ "files" :\r["/a" ,\n"/b"]}\r]\n}')" \
    '{"withheld": 0, "groups": [{"file_len": 0, "files": ["/a", "/b"]}]}'
report_reads "the first three-byte form and a four-byte form led by F1 are read" \
    "$(printf '{"groups": [{"files": ["/\340\240\200", "/\361\200\200\200"]}]}')" \
    '{"withheld": 0, "groups": [{"file_len": 0, "files": ["/\u0800", "/\ud8c0\udc00"]}]}'
# The writer writes a byte of a name that is not UTF-8 this way.
report_reads "a lone surrogate from U+DC80 to U+DCFF is that byte" \
    '{"groups": [{"files": ["/\udcff", "/\udc80\u00e9"]}]}' \
    '{"withheld": 0, "groups": [{"file_len": 0, "files": ["/\udcff", "/\udc80\u00e9"]}]}'
report_reads "fclones hex escapes are read in either case" \
    '{"groups": [{"files": ["/\\xc3\\xA9", "/\\x7F"]}]}' \
    '{"withheld": 0, "groups": [{"file_len": 0, "files": ["/\u00e9", "/\u007f"]}]}'

# ---- every prefix of a report is refused, never misread or crashed on ----
# Apple's clang ships no fuzzer, so this sweep over a report that reaches
# every kind of token stands in for one: each cut lands inside a different
# token or between two, and each must be refused in one line that names a
# byte, never read as a report or crashed on. The reader holds the report in
# a 64 KiB buffer, so a read past a cut's end that stays inside that buffer
# finds spare bytes there rather than stopping the sanitizer build; the sweep
# shows such a read only where it changes the answer.
full='{"header": {"stats": {"redundant_file_size": 12, "redundant_file_count": 3, "f": -1.5E+2, "t": [true, false, null]}}, "groups": [{"file_len": 4, "files": ["/x\\ty", "/\u00e9\ud83d\ude00\udcff", "q\"\\\\\\x41\/"]}, {"files": []}]}'
report_reads "the report the prefix sweep cuts is read whole" "$full" \
    '{"withheld": 0, "groups": [{"file_len": 4, "files": ["/x\ty", "/\u00e9\ud83d\ude00\udcff", "q\"\\A/"]}]}'
printf '%s' "$full" >"$WORK/full.json"
size=$(wc -c <"$WORK/full.json")
# From 1: macOS head refuses a count of 0, and the empty report has its own case.
n=1
bad=""
while [ "$n" -lt "$size" ]; do
    rc=0
    err=$(head -c "$n" "$WORK/full.json" | "$HELPER" 2>&1 >/dev/null) || rc=$?
    if [ "$rc" != 1 ] || [ "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" != 1 ] \
        || ! printf '%s\n' "$err" | grep -qx "$PARSE .* at byte [0-9][0-9]*"; then
        bad="$bad $n"
    fi
    n=$((n + 1))
done
assert_eq "report: every proper prefix is refused in one line" "$bad" ""

# ---- names as real fclones writes them ----
# fclones escapes a name twice, its own way and then JSON's, and the engine
# must undo both: these names hold every character it escapes and some it
# writes raw. Each must come back as the bytes of the file on disk.
d="$WORK/names"
mkdir -p "$d/t" "$WORK/home"
# A name is printf's format, so its octal escapes become the bytes.
for name in canon 'a\tb' 'a\nb' 'a\rb' 'a\033\303\251b' 'a\\nb' 'a\177b' 'bom\357\273\277x' \
    'ctl\001x' 'tab\013v' 'e\360\237\230\200moji' 'c1\302\200x' 'q"uote' 'u\342\200\250sep'; do
    # shellcheck disable=SC2059  # the name is the format, for its escapes
    printf 'same bytes in every file\n' >"$d/t/$(printf "$name")"
done
rc=0
HOME="$WORK/home" fclones group --format json "$d/t" >"$d/report.json" 2>/dev/null || rc=$?
assert_eq "fclones names: fclones wrote a report" "$rc" "0"
rc=0
"$HELPER" <"$d/report.json" >"$d/groups.json" 2>&1 || rc=$?
assert_eq "fclones names: the engine reads it" "$rc" "0"
# fclones lists a group's files in the order of their bytes. Each name below
# is the one made above, as JSON writes it, so the case also fails if a
# name read is not the file's bytes.
t="$d/t"
names="\"$t/a\\tb\", \"$t/a\\nb\", \"$t/a\\rb\", \"$t/a\\u001b\\u00e9b\", \"$t/a\\\\nb\", \"$t/a\\u007fb\""
names="$names, \"$t/bom\\ufeffx\", \"$t/c1\\u0080x\", \"$t/canon\", \"$t/ctl\\u0001x\", \"$t/e\\ud83d\\ude00moji\""
names="$names, \"$t/q\\\"uote\", \"$t/tab\\u000bv\", \"$t/u\\u2028sep\""
assert_eq "fclones names: every name comes back as the bytes on disk" "$(cat "$d/groups.json")" \
    "{\"withheld\": 0, \"groups\": [{\"file_len\": 25, \"files\": [$names]}]}"

# ---- the writer writes the form src/json.c describes, byte for byte ----
# The names hold every character JSON escapes, the ones it writes raw, both
# sizes of \u escape, a surrogate pair, and bytes that are not UTF-8. The
# report gives each name once in fclones' escaping with JSON's \u escapes and
# once with raw UTF-8, so both of the reader's paths reach the writer.
d="$WORK/writer"
mkdir -p "$d"
# The expected output is the shared-groups form of these names, and the report
# what fclones' escaping gives for them, with the raw UTF-8 as printf escapes
# to keep this file ASCII.
{
    printf '%s' '{"groups": [{"file_len": 7, "files": ["/ctl\\x01\\x02\\x03\\x04\\x05\\x06\\x07\\x08\\t\\n\\x0B\\x0C\\r\\x0E\\x0F\\x10\\x11\\x12\\x13\\x14\\x15\\x16\\x17\\x18\\x19\\x1A\\x1B\\x1C\\x1D\\x1E\\x1F\\x7F", "/punct \"\\\\/ ~", "/utf8 \u00e9 \u2028 \ufeff \ud83d\ude00 \udbff\udfff", "/not utf8 \\xFF \\xC3 \\xED\\xA0\\x80 \\xF4\\x90\\x80\\x80 \\xE2\\x82"]}, {"file_len": 18446744073709551615, "files": ["/ctl\\x01\\x02\\x03\\x04\\x05\\x06\\x07\\x08\\t\\n\\x0b\\x0c\\r\\x0e\\x0f\\x10\\x11\\x12\\x13\\x14\\x15\\x16\\x17\\x18\\x19\\x1a\\x1b\\x1c\\x1d\\x1e\\x1f\\x7f", "/punct \"\\\\/ ~", "/utf8 '
    printf '\303\251 \342\200\250 \357\273\277 \360\237\230\200 \364\217\277\277'
    printf '%s' '", "/not utf8 \\xff \\xc3 \\xed\\xa0\\x80 \\xf4\\x90\\x80\\x80 \\xe2\\x82"]}]}'
} >"$d/report.json"
printf '%s' '{"withheld": 0, "groups": [{"file_len": 7, "files": ["/ctl\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f\u007f", "/punct \"\\/ ~", "/utf8 \u00e9 \u2028 \ufeff \ud83d\ude00 \udbff\udfff", "/not utf8 \udcff \udcc3 \udced\udca0\udc80 \udcf4\udc90\udc80\udc80 \udce2\udc82"]}, {"file_len": 18446744073709551615, "files": ["/ctl\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b\u001c\u001d\u001e\u001f\u007f", "/punct \"\\/ ~", "/utf8 \u00e9 \u2028 \ufeff \ud83d\ude00 \udbff\udfff", "/not utf8 \udcff \udcc3 \udced\udca0\udc80 \udcf4\udc90\udc80\udc80 \udce2\udc82"]}]}' >"$d/expected.json"
rc=0
"$HELPER" <"$d/report.json" >"$d/written.json" 2>&1 || rc=$?
if [ "$rc" = 0 ] && cmp -s "$d/written.json" "$d/expected.json"; then
    pass "writer: the output is byte for byte the form expected"
else
    fail "writer: the output differs from the form expected (rc=$rc): $(cat "$d/written.json")"
fi

# ---- a report larger than the reader's first buffer and lists ----
# The reader grows its input buffer and its file and group lists as it goes;
# a report past every first size checks that nothing is lost or misplaced
# when they move.
d="$WORK/large"
mkdir -p "$d"
# The report is indented four spaces a level, and the expected output is in
# the shared-groups form.
n150=$(printf '%150s' '' | tr ' ' n)
{
    printf '{\n    "header": {\n        "stats": {\n            "redundant_file_count": 600\n        }\n    },\n    "groups": ['
    i=0
    while [ "$i" -lt 400 ]; do
        [ "$i" = 0 ] || printf ','
        printf '\n        {\n            "file_len": %d,\n            "files": [' "$i"
        k=0
        while [ "$k" -lt $((2 + i % 3)) ]; do
            [ "$k" = 0 ] || printf ','
            printf '\n                "/dir%04d/%s/%d"' "$i" "$n150" "$k"
            k=$((k + 1))
        done
        printf '\n            ]\n        }'
        i=$((i + 1))
    done
    printf '\n    ]\n}'
} >"$d/report.json"
{
    printf '{"withheld": 0, "groups": ['
    i=0
    while [ "$i" -lt 400 ]; do
        [ "$i" = 0 ] || printf ', '
        printf '{"file_len": %d, "files": [' "$i"
        k=0
        while [ "$k" -lt $((2 + i % 3)) ]; do
            [ "$k" = 0 ] || printf ', '
            printf '"/dir%04d/%s/%d"' "$i" "$n150" "$k"
            k=$((k + 1))
        done
        printf ']}'
        i=$((i + 1))
    done
    printf ']}'
} >"$d/expected.json"
rc=0
"$HELPER" <"$d/report.json" >"$d/written.json" 2>&1 || rc=$?
if [ "$rc" = 0 ] && [ "$(wc -c <"$d/report.json")" -gt 131072 ] && cmp -s "$d/written.json" "$d/expected.json"; then
    pass "large: a report past the first buffer and list sizes is read whole"
else
    fail "large: the groups read differ from the report's (rc=$rc)"
fi

# ---- the prefilter's withheld files join their groups ----
# fclones hashed only the file each set offered, so its other files belong
# with whichever group holds that file: the first such group, after the
# group's own files, in the order of the files that matched. A set whose
# offered file fclones left out forms a group of its own, after the report's,
# in the shared file's order. The order is the apply's order, and the first
# file of a group is the one the rest become clones of.
d="$WORK/merge"
mkdir -p "$d"
printf '%s' '{"groups": [{"file_len": 10, "files": ["A", "B"]}, {"file_len": 5, "files": ["C"]}, {"file_len": 30, "files": ["D", "E", "A"]}]}' >"$d/report.json"
# A shared path is the name's bytes as they are, with no fclones escaping.
printf '%s' '{"withheld": 6, "groups": [{"file_len": 30, "files": ["E", "e1"]}, {"file_len": 10, "files": ["A", "a1", "a2"]}, {"file_len": 30, "files": ["D", "d1"]}, {"file_len": 5, "files": ["C", "c1"]}, {"file_len": 7, "files": ["Z"]}, {"file_len": 9, "files": ["F\\x41", "f1"]}]}' >"$d/shared.json"
rc=0
out=$("$HELPER" --shared "$d/shared.json" <"$d/report.json" 2>&1) || rc=$?
assert_eq "merge: withheld files join the first group holding their offered file, in order" \
    "$rc:$out" \
    '0:{"withheld": 6, "groups": [{"file_len": 10, "files": ["A", "B", "a1", "a2"]}, {"file_len": 30, "files": ["D", "E", "A", "d1", "e1"]}, {"file_len": 5, "files": ["C", "c1"]}, {"file_len": 9, "files": ["F\\x41", "f1"]}]}'

# Members the prefilter does not write are skipped, as in the report.
printf '%s' '{"version": [1, {"x": null}], "withheld": 1, "groups": [{"files": ["/x", "/y"], "z": 1}]}' >"$d/extra.json"
rc=0
out=$(printf '{}' | "$HELPER" --shared "$d/extra.json" 2>&1) || rc=$?
assert_eq "merge: members the shared file adds are skipped" "$rc:$out" \
    '0:{"withheld": 1, "groups": [{"file_len": 0, "files": ["/x", "/y"]}]}'

# shared_error LABEL JSON REASON: the shared file JSON is refused with REASON.
shared_error() {
    printf '%s' "$2" >"$d/bad.json"
    rc=0
    err=$(printf '{}' | "$HELPER" --shared "$d/bad.json" 2>&1 >/dev/null) || rc=$?
    assert_eq "shared: $1" "$rc:$err" "1:error: could not read prefilter report $d/bad.json: $3"
}
shared_error "a file offered by two sets is refused" \
    '{"withheld": 2, "groups": [{"files": ["A", "a1"]}, {"files": ["A", "a2"]}]}' \
    "a file is offered by two groups at byte 62"
# Of several files offered twice, the one named is the second offer that
# comes first in the file, whatever order the names sort in.
shared_error "the first repeated offer in the file is the one named" \
    '{"withheld": 4, "groups": [{"files": ["B", "b1"]}, {"files": ["A", "a1"]}, {"files": ["B", "b2"]}, {"files": ["A", "a2"]}]}' \
    "a file is offered by two groups at byte 86"
shared_error "the repeated offer named is the first in the file when it also sorts first" \
    '{"withheld": 4, "groups": [{"files": ["A", "a1"]}, {"files": ["B", "b1"]}, {"files": ["A", "a2"]}, {"files": ["B", "b2"]}]}' \
    "a file is offered by two groups at byte 86"
shared_error "a missing comma is refused" '{"withheld": 0 "groups": []}' "expected ',' or '}' at byte 15"
shared_error "a negative withheld is refused" '{"withheld": -1, "groups": []}' \
    "expected a whole number at byte 13"
shared_error "a withheld count above 2^63 - 1 is refused" \
    '{"withheld": 9223372036854775808, "groups": []}' "withheld is above 2^63 - 1 at byte 1"
printf '%s' '{"withheld": 9223372036854775807, "groups": []}' >"$d/most.json"
rc=0
out=$(printf '{}' | "$HELPER" --shared "$d/most.json" 2>&1) || rc=$?
assert_eq "shared: a withheld count of 2^63 - 1 is read" "$rc:$out" \
    '0:{"withheld": 9223372036854775807, "groups": []}'
shared_error "a file that is not an object is refused" '[]' "expected an object at byte 0"
shared_error "withheld given twice is refused" '{"withheld": 0, "withheld": 0, "groups": []}' \
    "duplicate member at byte 16"
shared_error "groups given twice are refused" '{"withheld": 0, "groups": [], "groups": []}' \
    "duplicate member at byte 30"
shared_error "data after the file is refused" '{"withheld": 0, "groups": []} x' \
    "unexpected data after the end at byte 30"
shared_error "a file without withheld is refused" '{"groups": []}' 'no "withheld" member at byte 0'
shared_error "a file without groups is refused" '{"withheld": 0}' 'no "groups" member at byte 0'
shared_error "a group without files is refused" '{"withheld": 0, "groups": [{"file_len": 1}]}' \
    'a group has no "files" at byte 27'
shared_error "a NUL in a name is refused" '{"withheld": 1, "groups": [{"files": ["a\u0000", "b"]}]}' \
    "NUL in a file name at byte 38"
shared_error "malformed JSON is refused" '{"withheld": 0,' "unexpected end of input at byte 15"

# The file's name is any account's to choose: it is shown as a warning shows
# a path, and named in the error in the form src/failure.c writes.
rc=0
err=$(printf '{}' | "$HELPER" --shared "$d/no
such" 2>&1 >/dev/null) || rc=$?
assert_eq "shared: a missing file is named on one line" "$rc:$err" \
    "1:error: could not read prefilter report $d/no\\nsuch: [Errno 2] No such file or directory: '$d/no\\nsuch'"
rc=0
err=$(printf '{}' | "$HELPER" --shared "$d" 2>&1 >/dev/null) || rc=$?
assert_eq "shared: a directory is refused, named as an open failure names it" "$rc:$err" \
    "1:error: could not read prefilter report $d: [Errno 21] Is a directory: '$d'"

# A report that cannot be read is one line too. Standard input is a
# directory, which opens and fails when read, rather than closed: the first
# descriptor a process opens takes the lowest number free, so with 0 closed,
# whatever the runtime opens first would be read as the report.
rc=0
err=$("$HELPER" <"$d" 2>&1 >/dev/null) || rc=$?
assert_eq "report: a report that cannot be read is named on one line" "$rc:$err" \
    "1:error: could not read fclones JSON report: [Errno 21] Is a directory"

[ "$FAILED" -eq 0 ] || exit 1
RUN_COMPLETE=1
