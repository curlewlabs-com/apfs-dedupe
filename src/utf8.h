/*
 * Reading and writing UTF-8, which file names, the report and the messages
 * are in.
 */
#ifndef UTF8_H
#define UTF8_H

#include <stddef.h>
#include <stdint.h>

/*
 * The length of the well-formed UTF-8 sequence that starts at S, holding at
 * most LEN bytes (LEN at least 1), with its code point in *CODE; or 0 if
 * there is none.
 */
size_t utf8_sequence(const unsigned char *s, size_t len, uint32_t *code);

/* Writes CODE, a Unicode scalar value, to OUT as UTF-8 and returns its length. */
size_t utf8_encode(uint32_t code, unsigned char out[4]);

#endif
