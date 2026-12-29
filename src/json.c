/*
 * Reading and writing the engine's JSON: a reader that walks a document in
 * place, which report.c drives through the shapes it expects, and the writer
 * of the prefilter's shared-groups file.
 *
 * The reader takes JSON as RFC 8259 defines it and nothing more: no NaN or
 * Infinity, no byte order mark, no raw control character in a string, and
 * text that is well-formed UTF-8. The documents come from fclones and from
 * the prefilter, neither of which writes anything else, and any account can
 * shape the files a report names, so the reader refuses what it was not made
 * for rather than guessing.
 *
 * A string is decoded over its own bytes, which an escape can only shorten,
 * so a file name read from a report is a pointer into the report and nothing
 * is copied. A \u escape of a lone surrogate from U+DC80 to U+DCFF stands for
 * the byte that is its low eight bits, which is how Python's json.dump writes
 * a byte of a file name that is not UTF-8; any other lone surrogate is
 * refused, since it names no file. Skipped values nest at most MAX_DEPTH
 * deep, so a hostile document cannot exhaust the stack.
 *
 * The writer's output is what Python's json.dump writes with its defaults:
 * ", " between items and ": " after a name, every character outside printable
 * ASCII as a \u escape in lowercase hex (a pair of them past U+FFFF), the
 * escapes \", \\, \b, \f, \n, \r and \t, and a byte that is not part of
 * well-formed UTF-8 as the lone surrogate the reader takes back.
 */
#include "json.h"

#include <string.h>

#include "utf8.h"

enum { MAX_DEPTH = 64 };

void json_init(struct json *j, char *buf, size_t len) {
    *j = (struct json){.buf = buf, .len = len};
}

static bool fail_at(struct json *j, size_t at, const char *why) {
    if (j->error == NULL) {
        j->error = why;
        j->error_at = at;
    }
    return false;
}

bool json_fail(struct json *j, size_t at, const char *why) { return fail_at(j, at, why); }

static void skip_space(struct json *j) {
    while (j->pos < j->len) {
        char c = j->buf[j->pos];
        if (c != ' ' && c != '\t' && c != '\n' && c != '\r') {
            break;
        }
        j->pos++;
    }
}

/* The next byte after any whitespace, or -1 at the end. */
static int peek(struct json *j) {
    skip_space(j);
    return j->pos < j->len ? (unsigned char)j->buf[j->pos] : -1;
}

static bool expect(struct json *j, char c, const char *why) {
    int next = peek(j);
    if (next == -1) {
        return fail_at(j, j->pos, "unexpected end of input");
    }
    if (next != (unsigned char)c) {
        return fail_at(j, j->pos, why);
    }
    j->pos++;
    return true;
}

bool json_open(struct json *j, char opener) {
    return expect(j, opener, opener == '{' ? "expected an object" : "expected an array");
}

bool json_more(struct json *j, char closer, size_t index, bool *more) {
    int next = peek(j);
    if (next == -1) {
        return fail_at(j, j->pos, "unexpected end of input");
    }
    if (next == (unsigned char)closer) {
        j->pos++;
        *more = false;
        return true;
    }
    if (index > 0) {
        if (next != ',') {
            return fail_at(j, j->pos,
                           closer == '}' ? "expected ',' or '}'" : "expected ',' or ']'");
        }
        j->pos++;
    }
    *more = true;
    return true;
}

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

/* Reads the four hex digits of a \u escape whose backslash is at AT. */
static bool read_hex4(struct json *j, size_t at, uint32_t *out) {
    if (j->len - j->pos < 4) {
        return fail_at(j, j->len, "unexpected end of input");
    }
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        int d = hex_digit(j->buf[j->pos + (size_t)i]);
        if (d < 0) {
            return fail_at(j, at, "invalid \\u escape");
        }
        v = v << 4 | (uint32_t)d;
    }
    j->pos += 4;
    *out = v;
    return true;
}

/*
 * Reads the rest of a \u escape whose backslash is at AT, the "\u" already
 * read, into the bytes it stands for at OUT, and returns how many.
 */
static size_t read_unicode_escape(struct json *j, size_t at, unsigned char out[4]) {
    uint32_t code;
    if (!read_hex4(j, at, &code)) {
        return 0;
    }
    if (code >= 0xd800 && code <= 0xdbff && j->len - j->pos >= 2 && j->buf[j->pos] == '\\' &&
        j->buf[j->pos + 1] == 'u') {
        size_t saved = j->pos;
        uint32_t low;
        j->pos += 2;
        if (!read_hex4(j, saved, &low)) {
            return 0;
        }
        if (low >= 0xdc00 && low <= 0xdfff) {
            return utf8_encode(0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00), out);
        }
        j->pos = saved;
    }
    if (code >= 0xdc80 && code <= 0xdcff) {
        out[0] = (unsigned char)(code & 0xff);
        return 1;
    }
    if (code >= 0xd800 && code <= 0xdfff) {
        fail_at(j, at, "unpaired surrogate");
        return 0;
    }
    return utf8_encode(code, out);
}

bool json_string(struct json *j, struct path *out) {
    if (!expect(j, '"', "expected a string")) {
        return false;
    }
    char *start = j->buf + j->pos;
    size_t w = j->pos;
    for (;;) {
        if (j->pos >= j->len) {
            return fail_at(j, j->len, "unexpected end of input");
        }
        unsigned char c = (unsigned char)j->buf[j->pos];
        if (c == '"') {
            j->pos++;
            break;
        }
        if (c < 0x20) {
            return fail_at(j, j->pos, "control character in a string");
        }
        if (c != '\\') {
            uint32_t code;
            size_t n =
                utf8_sequence((const unsigned char *)j->buf + j->pos, j->len - j->pos, &code);
            if (n == 0) {
                return fail_at(j, j->pos, "invalid UTF-8");
            }
            memmove(j->buf + w, j->buf + j->pos, n);
            w += n;
            j->pos += n;
            continue;
        }
        size_t at = j->pos;
        if (j->len - j->pos < 2) {
            return fail_at(j, j->len, "unexpected end of input");
        }
        char e = j->buf[j->pos + 1];
        j->pos += 2;
        static const char from[] = "\"\\/bfnrt", to[] = "\"\\/\b\f\n\r\t";
        const char *simple = e != '\0' ? strchr(from, e) : NULL;
        if (simple != NULL) {
            j->buf[w++] = to[simple - from];
        } else if (e == 'u') {
            unsigned char bytes[4];
            size_t n = read_unicode_escape(j, at, bytes);
            if (n == 0) {
                return false;
            }
            memcpy(j->buf + w, bytes, n);
            w += n;
        } else {
            return fail_at(j, at, "invalid escape");
        }
    }
    out->bytes = start;
    out->len = (size_t)(j->buf + w - start);
    /* w is at most the closing quote's offset, which has been read. */
    j->buf[w] = '\0';
    return true;
}

bool json_key(struct json *j, struct path *key) {
    return json_string(j, key) && expect(j, ':', "expected ':'");
}

bool json_key_is(const struct path *key, const char *name) {
    return key->len == strlen(name) && memcmp(key->bytes, name, key->len) == 0;
}

static bool is_digit(struct json *j) {
    return j->pos < j->len && j->buf[j->pos] >= '0' && j->buf[j->pos] <= '9';
}

static bool skip_digits(struct json *j) {
    if (!is_digit(j)) {
        return j->pos < j->len ? fail_at(j, j->pos, "invalid number")
                               : fail_at(j, j->pos, "unexpected end of input");
    }
    while (is_digit(j)) {
        j->pos++;
    }
    return true;
}

static bool skip_number(struct json *j) {
    if (j->buf[j->pos] == '-') {
        j->pos++;
    }
    if (j->pos < j->len && j->buf[j->pos] == '0') {
        j->pos++;
    } else if (!skip_digits(j)) {
        return false;
    }
    if (j->pos < j->len && j->buf[j->pos] == '.') {
        j->pos++;
        if (!skip_digits(j)) {
            return false;
        }
    }
    if (j->pos < j->len && (j->buf[j->pos] == 'e' || j->buf[j->pos] == 'E')) {
        j->pos++;
        if (j->pos < j->len && (j->buf[j->pos] == '+' || j->buf[j->pos] == '-')) {
            j->pos++;
        }
        if (!skip_digits(j)) {
            return false;
        }
    }
    return true;
}

bool json_uint(struct json *j, uint64_t *out) {
    int next = peek(j);
    if (next == -1) {
        return fail_at(j, j->pos, "unexpected end of input");
    }
    size_t at = j->pos;
    if (next != '-' && (next < '0' || next > '9')) {
        return fail_at(j, at, "expected a number");
    }
    if (!skip_number(j)) {
        return false;
    }
    const char *s = j->buf + at;
    size_t n = j->pos - at;
    if (s[0] == '-' || memchr(s, '.', n) != NULL || memchr(s, 'e', n) != NULL ||
        memchr(s, 'E', n) != NULL) {
        return fail_at(j, at, "expected a whole number");
    }
    uint64_t v = 0;
    for (size_t i = 0; i < n; i++) {
        uint64_t d = (uint64_t)(s[i] - '0');
        if (v > (UINT64_MAX - d) / 10) {
            return fail_at(j, at, "number out of range");
        }
        v = v * 10 + d;
    }
    *out = v;
    return true;
}

static bool skip_literal(struct json *j, const char *word) {
    size_t n = strlen(word);
    if (j->len - j->pos < n || memcmp(j->buf + j->pos, word, n) != 0) {
        return fail_at(j, j->pos, "expected a value");
    }
    j->pos += n;
    return true;
}

static bool skip_value(struct json *j, int depth) {
    int next = peek(j);
    if (next == -1) {
        return fail_at(j, j->pos, "unexpected end of input");
    }
    if (next == '"') {
        struct path ignored;
        return json_string(j, &ignored);
    }
    if (next == '{' || next == '[') {
        if (depth >= MAX_DEPTH) {
            return fail_at(j, j->pos, "nested too deeply");
        }
        char closer = next == '{' ? '}' : ']';
        j->pos++;
        bool more;
        for (size_t i = 0; json_more(j, closer, i, &more); i++) {
            if (!more) {
                return true;
            }
            struct path key;
            if (closer == '}' && !json_key(j, &key)) {
                return false;
            }
            if (!skip_value(j, depth + 1)) {
                return false;
            }
        }
        return false;
    }
    if (next == '-' || (next >= '0' && next <= '9')) {
        return skip_number(j);
    }
    if (next == 't') {
        return skip_literal(j, "true");
    }
    if (next == 'f') {
        return skip_literal(j, "false");
    }
    if (next == 'n') {
        return skip_literal(j, "null");
    }
    return fail_at(j, j->pos, "expected a value");
}

bool json_skip(struct json *j) { return skip_value(j, 0); }

bool json_end(struct json *j) {
    if (peek(j) != -1) {
        return fail_at(j, j->pos, "unexpected data after the end");
    }
    return true;
}

static void write_string(FILE *out, const struct path *p) {
    const unsigned char *s = (const unsigned char *)p->bytes;
    size_t i = 0;
    putc('"', out);
    while (i < p->len) {
        uint32_t c;
        size_t n = utf8_sequence(s + i, p->len - i, &c);
        if (n == 0) {
            fprintf(out, "\\udc%02x", s[i]);
            i++;
            continue;
        }
        i += n;
        static const char from[] = "\"\\\b\f\n\r\t", to[] = "\"\\bfnrt";
        const char *simple = c != 0 && c < 0x80 ? strchr(from, (int)c) : NULL;
        if (simple != NULL) {
            putc('\\', out);
            putc(to[simple - from], out);
        } else if (c >= 0x20 && c < 0x7f) {
            putc((int)c, out);
        } else if (c < 0x10000) {
            fprintf(out, "\\u%04x", (unsigned)c);
        } else {
            uint32_t v = c - 0x10000;
            fprintf(out, "\\u%04x\\u%04x", (unsigned)(0xd800 | v >> 10),
                    (unsigned)(0xdc00 | (v & 0x3ff)));
        }
    }
    putc('"', out);
}

bool json_write_shared(FILE *out, uint64_t withheld, const struct shared_set *sets, size_t count) {
    fprintf(out, "{\"withheld\": %llu, \"groups\": [", (unsigned long long)withheld);
    for (size_t i = 0; i < count; i++) {
        fprintf(out, "%s{\"file_len\": %llu, \"files\": [", i > 0 ? ", " : "",
                (unsigned long long)sets[i].file_len);
        for (size_t f = 0; f < sets[i].count; f++) {
            if (f > 0) {
                fputs(", ", out);
            }
            write_string(out, &sets[i].files[f]);
        }
        fputs("]}", out);
    }
    fputs("]}", out);
    return !ferror(out);
}
