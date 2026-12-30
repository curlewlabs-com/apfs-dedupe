/*
 * The text of a failed system call: "[Errno N] ", the errno's text with its
 * context, and the file name the call was given, as print_quoted (quote.c)
 * writes it. The form is the one earlier releases printed, kept so that a log
 * reads the same across releases.
 */
#include "failure.h"

#include <string.h>

#include "quote.h"

struct failure failure_of(int error) { return (struct failure){.error = error}; }

struct failure failure_named(int error, const char *name, size_t name_len) {
    return (struct failure){.error = error, .name = name, .name_len = name_len};
}

void print_failure(FILE *out, const struct failure *f) {
    fprintf(out, "[Errno %d] ", f->error);
    if (f->text != NULL) {
        fputs(f->text, out);
    } else {
        if (f->context != NULL) {
            fprintf(out, "%s: ", f->context);
        }
        fputs(strerror(f->error), out);
    }
    if (f->name != NULL) {
        fputs(": ", out);
        print_quoted(out, f->name, f->name_len);
    }
}
