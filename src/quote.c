/*
 * How a name appears in a message. Any account can name a file, so a name can
 * hold a newline that would forge a second line in a log, a terminal escape,
 * or bytes that are not UTF-8.
 *
 * A name is written as it is, but for these, which are written as backslash
 * escapes, so a backslash in the output always starts one:
 *
 *   - a backslash as \\, and tab, newline and carriage return as \t, \n, \r;
 *   - every other byte of an ASCII control, DEL or a C1 control (U+0080 to
 *     U+009F), which a terminal can take as the start of a command, as \xNN;
 *   - every byte that is not part of a well-formed UTF-8 sequence as \xNN;
 *   - every byte of the code points below as \xNN:
 *     - U+2028 and U+2029, the line and paragraph separators, which some
 *       viewers show as the end of a line;
 *     - the code points of Unicode's Bidi_Control property, which change the
 *       order a line is shown in: U+061C, U+200E and U+200F, the invisible
 *       directional marks, and U+202A to U+202E and U+2066 to U+2069, the
 *       embeddings, overrides and isolates.
 *
 * So the output is ASCII but for well-formed UTF-8 above U+009F, and the
 * escapes give back the name's bytes.
 */
#include "quote.h"
#include "utf8.h"

#include <stdbool.h>
#include <stdint.h>

/* Whether the well-formed sequence for C is written as \xNN bytes. */
static bool escaped(uint32_t c) {
    return c < 0x20 || (c >= 0x7f && c <= 0x9f) || c == 0x061c || c == 0x200e || c == 0x200f ||
           c == 0x2028 || c == 0x2029 || (c >= 0x202a && c <= 0x202e) ||
           (c >= 0x2066 && c <= 0x2069);
}

void print_path(FILE *out, const char *path, size_t len) {
    const unsigned char *s = (const unsigned char *)path;
    size_t i = 0;
    while (i < len) {
        uint32_t c;
        size_t n = utf8_sequence(s + i, len - i, &c);
        if (n == 0) {
            fprintf(out, "\\x%02x", s[i]);
            n = 1;
        } else if (c == '\\') {
            fputs("\\\\", out);
        } else if (c == '\t') {
            fputs("\\t", out);
        } else if (c == '\n') {
            fputs("\\n", out);
        } else if (c == '\r') {
            fputs("\\r", out);
        } else if (escaped(c)) {
            for (size_t k = 0; k < n; k++) {
                fprintf(out, "\\x%02x", s[i + k]);
            }
        } else {
            fwrite(s + i, 1, n, out);
        }
        i += n;
    }
}
