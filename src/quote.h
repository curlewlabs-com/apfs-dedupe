/*
 * How a name appears in a message, whatever bytes it holds.
 */
#ifndef QUOTE_H
#define QUOTE_H

#include <stddef.h>
#include <stdio.h>

/* Writes the LEN bytes at PATH to OUT, quoted and escaped; see quote.c. */
void print_quoted(FILE *out, const char *path, size_t len);

/* Writes the LEN bytes at PATH to OUT as a plan or warning line shows them. */
void print_path(FILE *out, const char *path, size_t len);

/*
 * Writes the LEN bytes at NAME to OUT unquoted, escaping only the bytes that
 * are not UTF-8; see quote.c. A newline in the name is written as it is.
 */
void print_name(FILE *out, const char *name, size_t len);

#endif
