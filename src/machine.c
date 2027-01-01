/*
 * What the engine asks of the machine it runs on: the clock.
 *
 * CLOCK_UPTIME_RAW, which is mach_absolute_time and monotonic, so a change to
 * the wall clock cannot move an interval the engine measures. Reading it in
 * one place leaves a test one call, clock_gettime_nsec_np, to replace to move
 * time.
 */
#include "machine.h"

#include <stdint.h>
#include <time.h>

uint64_t monotonic_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
