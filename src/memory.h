/*
 * Allocating memory. The engine cannot do its work without it, so a failed
 * allocation ends the run with one line rather than being handled where it
 * happens.
 */
#ifndef MEMORY_H
#define MEMORY_H

#include <stddef.h>

/* Room for COUNT items of SIZE bytes, uninitialized; never NULL. */
void *alloc_array(size_t count, size_t size);

/* P, NULL or what alloc_array or grow_array returned, resized to COUNT items of SIZE bytes. */
void *grow_array(void *p, size_t count, size_t size);

#endif
