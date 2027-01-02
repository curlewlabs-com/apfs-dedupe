/*
 * Reading and writing UTF-8. A sequence is well-formed by the ranges of Table
 * 3-7 in the Unicode Standard, which exclude overlong forms, surrogates and
 * code points past U+10FFFF, so whatever passes here is text that every
 * reader decodes the same way.
 */
#include "utf8.h"

size_t utf8_sequence(const unsigned char *s, size_t len, uint32_t *code) {
    size_t n;
    uint32_t c;
    unsigned char low = 0x80, high = 0xbf;

    if (s[0] < 0x80) {
        *code = s[0];
        return 1;
    }
    if (s[0] >= 0xc2 && s[0] <= 0xdf) {
        n = 2;
        c = s[0] & 0x1fu;
    } else if (s[0] >= 0xe0 && s[0] <= 0xef) {
        n = 3;
        c = s[0] & 0x0fu;
        if (s[0] == 0xe0) {
            low = 0xa0;
        } else if (s[0] == 0xed) {
            high = 0x9f;
        }
    } else if (s[0] >= 0xf0 && s[0] <= 0xf4) {
        n = 4;
        c = s[0] & 0x07u;
        if (s[0] == 0xf0) {
            low = 0x90;
        } else if (s[0] == 0xf4) {
            high = 0x8f;
        }
    } else {
        return 0;
    }
    if (len < n) {
        return 0;
    }
    for (size_t i = 1; i < n; i++) {
        if (s[i] < low || s[i] > high) {
            return 0;
        }
        low = 0x80;
        high = 0xbf;
        c = c << 6 | (s[i] & 0x3fu);
    }
    *code = c;
    return n;
}

size_t utf8_encode(uint32_t code, unsigned char out[4]) {
    if (code < 0x80) {
        out[0] = (unsigned char)code;
        return 1;
    }
    if (code < 0x800) {
        out[0] = (unsigned char)(0xc0 | code >> 6);
        out[1] = (unsigned char)(0x80 | (code & 0x3f));
        return 2;
    }
    if (code < 0x10000) {
        out[0] = (unsigned char)(0xe0 | code >> 12);
        out[1] = (unsigned char)(0x80 | (code >> 6 & 0x3f));
        out[2] = (unsigned char)(0x80 | (code & 0x3f));
        return 3;
    }
    out[0] = (unsigned char)(0xf0 | code >> 18);
    out[1] = (unsigned char)(0x80 | (code >> 12 & 0x3f));
    out[2] = (unsigned char)(0x80 | (code >> 6 & 0x3f));
    out[3] = (unsigned char)(0x80 | (code & 0x3f));
    return 4;
}
