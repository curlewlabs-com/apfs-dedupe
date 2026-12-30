/*
 * What the engine asks of the machine it runs on.
 */
#ifndef MACHINE_H
#define MACHINE_H

#include <stdint.h>

/* The macOS major version, such as 15 or 26, or -1 if it cannot be read. */
int macos_major(void);

/* Nanoseconds on a clock that only moves forward and stops while the Mac sleeps. */
uint64_t monotonic_ns(void);

#endif
