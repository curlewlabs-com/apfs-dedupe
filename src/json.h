/*
 * The JSON forms the engine reads and writes: fclones' report and the
 * prefilter's shared-groups file.
 */
#ifndef JSON_H
#define JSON_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "path.h"

/*
 * A document being read. Strings are decoded into the document's own bytes,
 * so a string read from it lives as long as the buffer does. Every function
 * below returns false once reading has failed, with error saying why and
 * error_at the offset of the byte where it was found.
 */
struct json {
    char *buf;
    size_t len;
    size_t pos;
    const char *error;
    size_t error_at;
};

void json_init(struct json *j, char *buf, size_t len);

/* Stops reading with WHY found at offset AT, for a caller's own check; returns false. */
bool json_fail(struct json *j, size_t at, const char *why);

/* Reads '{' or '[', whichever OPENER is. */
bool json_open(struct json *j, char opener);

/*
 * Before item INDEX (from 0) of the object or array that CLOSER ends: sets
 * *more and reads the comma before the item, or sets *more false and reads
 * the closer.
 */
bool json_more(struct json *j, char closer, size_t index, bool *more);

/* Reads a member's name and the colon after it. */
bool json_key(struct json *j, struct path *key);

/* Whether KEY is NAME. */
bool json_key_is(const struct path *key, const char *name);

/* Reads a string. It may hold a NUL, which a caller that cannot carry one refuses. */
bool json_string(struct json *j, struct path *out);

/* Reads a number written as a whole number from 0 to UINT64_MAX. */
bool json_uint(struct json *j, uint64_t *out);

/* The value of the hex digit C, in either case, or -1 if it is not one. */
int hex_value(char c);

/* Reads any value and discards it. */
bool json_skip(struct json *j);

/* Checks that nothing but whitespace is left. */
bool json_end(struct json *j);

/*
 * One set of the prefilter's clones of one file, of FILE_LEN bytes each: the
 * file it offered fclones, then those it withheld.
 */
struct shared_set {
    uint64_t file_len;
    const struct path *files;
    size_t count;
};

/*
 * Writes the shared-groups file, byte for byte as Python's json.dump writes
 * the same document with its defaults (json.c), WITHHELD being the count of
 * files the prefilter withheld, and returns whether the stream took it
 * without an error.
 */
bool json_write_shared(FILE *out, uint64_t withheld, const struct shared_set *sets, size_t count);

#endif
