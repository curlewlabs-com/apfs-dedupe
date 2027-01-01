/*
 * The text of a failed system call: the file name the call was given, what
 * was being done, and the error's text, each but the last followed by a
 * colon.
 */
#include "failure.h"

#include <stdbool.h>
#include <string.h>

#include "quote.h"

struct failure failure_of(int error) { return (struct failure){.error = error}; }

struct failure failure_named(int error, const char *name, size_t name_len) {
    return (struct failure){.error = error, .name = name, .name_len = name_len};
}

static bool names_file(const struct failure *f, const struct path *file) {
    const char *slash = strrchr(file->bytes, '/');
    const char *base = slash != NULL ? slash + 1 : file->bytes;
    size_t base_len = file->len - (size_t)(base - file->bytes);
    return (f->name_len == file->len && memcmp(f->name, file->bytes, file->len) == 0) ||
           (f->name_len == base_len && memcmp(f->name, base, base_len) == 0);
}

void print_failure(FILE *out, const struct failure *f, const struct path *file) {
    if (f->name != NULL && (file == NULL || !names_file(f, file))) {
        print_path(out, f->name, f->name_len);
        fputs(": ", out);
    }
    if (f->text != NULL) {
        fputs(f->text, out);
        return;
    }
    if (f->context != NULL) {
        fprintf(out, "%s: ", f->context);
    }
    fputs(strerror(f->error), out);
}
