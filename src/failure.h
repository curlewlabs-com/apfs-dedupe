/*
 * A failed system call, as a message names it.
 */
#ifndef FAILURE_H
#define FAILURE_H

#include <stddef.h>
#include <stdio.h>

/*
 * What failed, kept until whoever decides what the failure means names it.
 * The text is Python's str() of the OSError its engine raised for the same
 * call, so messages read the same as before:
 *
 *   [Errno 13] Permission denied: 'f'
 *   [Errno 13] cannot set the creation time: Permission denied
 *   [Errno 1] work directory is not private to this user: '/w'
 */
struct failure {
    int error;           /* the errno value */
    const char *context; /* said before the errno's text, or NULL */
    const char *text;    /* said instead of the errno's text, or NULL */
    const char *name;    /* the file name the call was given, or NULL */
    size_t name_len;
};

/* A call given no file name, or a name the message should not repeat, failed with ERROR. */
struct failure failure_of(int error);

/* A call given the NAME_LEN bytes at NAME failed with ERROR. */
struct failure failure_named(int error, const char *name, size_t name_len);

/* Writes F's text, without a newline. */
void print_failure(FILE *out, const struct failure *f);

#endif
