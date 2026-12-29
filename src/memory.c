/*
 * Allocating memory. A size is always given as a count and an item size, and
 * their product is checked, since a count can come from input any account
 * can shape and a product that wraps would allocate less than the caller then
 * writes.
 */
#include "memory.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static _Noreturn void out_of_memory(void) {
    fputs("error: out of memory\n", stderr);
    exit(1);
}

static size_t bytes_for(size_t count, size_t size) {
    if (size != 0 && count > SIZE_MAX / size) {
        out_of_memory();
    }
    /* malloc(0) may return NULL, which would read as a failure. */
    return count * size == 0 ? 1 : count * size;
}

void *alloc_array(size_t count, size_t size) {
    void *p = malloc(bytes_for(count, size));
    if (p == NULL) {
        out_of_memory();
    }
    return p;
}

void *grow_array(void *p, size_t count, size_t size) {
    void *q = realloc(p, bytes_for(count, size));
    if (q == NULL) {
        out_of_memory();
    }
    return q;
}
