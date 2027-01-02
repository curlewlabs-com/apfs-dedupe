/*
 * Sizes and durations as the run's messages give them.
 */
#ifndef HUMAN_H
#define HUMAN_H

#include <stdint.h>
#include <stdio.h>

/* "1.5 MiB": one decimal, in binary units up to TiB. */
void print_size(FILE *out, uint64_t bytes);

/* "45s", "1m05s" or "2h03m". */
void print_duration(FILE *out, int64_t seconds);

/* "4.0 MiB allocated (4.0 MiB logical)": what a clone frees, then what fclones counted. */
void print_space(FILE *out, uint64_t logical, uint64_t allocated);

#endif
