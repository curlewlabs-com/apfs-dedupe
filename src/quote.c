/*
 * How a name appears in a message. Any account can name a file, so a name can
 * hold a newline that would forge a second line in a log, a terminal escape,
 * or bytes that are not UTF-8.
 *
 * Each form is one the Python engine wrote, so logs read the same whichever
 * version of the tool wrote them, and each takes the name decoded as UTF-8
 * with invalid bytes kept. print_name writes the name as Python writes such a
 * str to stderr: valid UTF-8 as it is, and a byte that does not start a
 * well-formed UTF-8 sequence as \udcNN, where NN is the byte. print_quoted is
 * Python's repr(), the form an error message names a file in:
 *
 *   - in single quotes, or in double quotes if the name holds a single quote
 *     and no double quote;
 *   - the quote in use and a backslash escaped with a backslash;
 *   - tab, newline and carriage return as \t, \n and \r;
 *   - any other character that is not printable as \xNN, \uNNNN or
 *     \UNNNNNNNN by its code point;
 *   - a byte that does not start a well-formed UTF-8 sequence as \udcNN,
 *     where NN is the byte.
 *
 * print_path is the form a plan line, a skip line or a warning names a file
 * in: the name as it is when every character is printable and none is a
 * backslash, so the common case reads plainly, and otherwise what repr()
 * writes between its quotes, so a backslash in the output always starts an
 * escape.
 *
 * Printable means not a control, format, private-use, surrogate or separator
 * character, other than the space, and not a noncharacter. Python also counts
 * a code point unassigned in its Unicode version as not printable; that set
 * changes with each Unicode release, so here an unassigned code point is
 * printed as it is.
 */
#include "quote.h"
#include "utf8.h"

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

/*
 * The code points from U+0080 up that are controls, format characters,
 * private-use characters, surrogates or separators, as Unicode 16.0 assigns
 * them (Unicode 17.0 changes none of them).
 */
static const struct {
    uint32_t first, last;
} not_printable[] = {
    {0x80, 0xa0},       {0xad, 0xad},       {0x600, 0x605},       {0x61c, 0x61c},
    {0x6dd, 0x6dd},     {0x70f, 0x70f},     {0x890, 0x891},       {0x8e2, 0x8e2},
    {0x1680, 0x1680},   {0x180e, 0x180e},   {0x2000, 0x200f},     {0x2028, 0x202f},
    {0x205f, 0x2064},   {0x2066, 0x206f},   {0x3000, 0x3000},     {0xd800, 0xf8ff},
    {0xfeff, 0xfeff},   {0xfff9, 0xfffb},   {0x110bd, 0x110bd},   {0x110cd, 0x110cd},
    {0x13430, 0x1343f}, {0x1bca0, 0x1bca3}, {0x1d173, 0x1d17a},   {0xe0001, 0xe0001},
    {0xe0020, 0xe007f}, {0xf0000, 0xffffd}, {0x100000, 0x10fffd},
};

static bool printable(uint32_t c) {
    if (c < 0x80) {
        return c >= 0x20 && c != 0x7f;
    }
    if ((c & 0xfffe) == 0xfffe || (c >= 0xfdd0 && c <= 0xfdef)) {
        return false;
    }
    for (size_t i = 0; i < sizeof not_printable / sizeof not_printable[0]; i++) {
        if (c >= not_printable[i].first && c <= not_printable[i].last) {
            return false;
        }
    }
    return true;
}

static void print_code_point(FILE *out, uint32_t c) {
    if (c < 0x100) {
        fprintf(out, "\\x%02x", c);
    } else if (c < 0x10000) {
        fprintf(out, "\\u%04x", c);
    } else {
        fprintf(out, "\\U%08x", c);
    }
}

void print_name(FILE *out, const char *name, size_t len) {
    const unsigned char *s = (const unsigned char *)name;
    size_t i = 0;
    while (i < len) {
        uint32_t c;
        size_t n = utf8_sequence(s + i, len - i, &c);
        if (n == 0) {
            fprintf(out, "\\udc%02x", s[i]);
            i++;
        } else {
            fwrite(s + i, 1, n, out);
            i += n;
        }
    }
}

/*
 * The quote Python's repr() would put around the LEN bytes at S: a double
 * quote if they hold a single quote and no double quote, else a single one.
 */
static int repr_quote(const unsigned char *s, size_t len) {
    bool single = memchr(s, '\'', len) != NULL;
    bool dbl = memchr(s, '"', len) != NULL;
    return single && !dbl ? '"' : '\'';
}

/* What repr() writes between its quotes, with QUOTE the one it chose. */
static void print_escaped(FILE *out, const unsigned char *s, size_t len, int quote) {
    size_t i = 0;
    while (i < len) {
        uint32_t c;
        size_t n = utf8_sequence(s + i, len - i, &c);
        if (n == 0) {
            fprintf(out, "\\udc%02x", s[i]);
            i++;
            continue;
        }
        if (c == (uint32_t)quote || c == '\\') {
            putc('\\', out);
            putc((int)c, out);
        } else if (c == '\t') {
            fputs("\\t", out);
        } else if (c == '\n') {
            fputs("\\n", out);
        } else if (c == '\r') {
            fputs("\\r", out);
        } else if (printable(c)) {
            fwrite(s + i, 1, n, out);
        } else {
            print_code_point(out, c);
        }
        i += n;
    }
}

/* Whether every character is printable and none is a backslash. */
static bool shown_as_it_is(const unsigned char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        uint32_t c;
        size_t n = utf8_sequence(s + i, len - i, &c);
        if (n == 0 || c == '\\' || !printable(c)) {
            return false;
        }
        i += n;
    }
    return true;
}

void print_quoted(FILE *out, const char *path, size_t len) {
    const unsigned char *s = (const unsigned char *)path;
    int quote = repr_quote(s, len);
    putc(quote, out);
    print_escaped(out, s, len, quote);
    putc(quote, out);
}

void print_path(FILE *out, const char *path, size_t len) {
    const unsigned char *s = (const unsigned char *)path;
    if (shown_as_it_is(s, len)) {
        fwrite(s, 1, len, out);
    } else {
        print_escaped(out, s, len, repr_quote(s, len));
    }
}
