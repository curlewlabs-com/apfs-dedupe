/*
 * How a name appears in a message, whatever bytes it holds.
 */
#ifndef QUOTE_H
#define QUOTE_H

#include <stddef.h>
#include <stdio.h>

/* Writes the LEN bytes at PATH to OUT, with the escapes quote.c names. */
void print_path(FILE *out, const char *path, size_t len);

#endif
