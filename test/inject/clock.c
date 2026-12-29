/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, gives the
 * engine's monotonic clock the time a test chooses, so a test can cross an
 * interval at an exact moment without waiting for it.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   clock    the time in nanoseconds, a decimal number. Absent, the time is
 *            0, so a run whose test sets no time sees a clock that never
 *            moves and crosses no interval.
 *
 * Only CLOCK_UPTIME_RAW, the clock the engine reads, is replaced; without
 * INJECT_STATE nothing is.
 */
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

#include "inject.h"

static uint64_t clock_as_set(clockid_t clock) {
    if (clock != CLOCK_UPTIME_RAW || !inject_started || getenv("INJECT_STATE") == NULL) {
        return clock_gettime_nsec_np(clock);
    }
    char value[32];
    if (!read_state("clock", value, sizeof value)) {
        return 0;
    }
    return strtoull(value, NULL, 10);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    uint64_t (*replacement)(clockid_t);
    uint64_t (*replacee)(clockid_t);
} interpose_clock = {clock_as_set, clock_gettime_nsec_np};
