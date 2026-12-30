/*
 * Sizes and durations as the run's messages give them. The forms are the
 * ones earlier releases printed, kept so that a log reads the same across
 * releases.
 *
 * A size is converted to a double and divided by 1024 until it is below 1024
 * or reaches TiB, the last unit, then printed with one decimal, which printf
 * rounds from the double's exact value. A duration is whole seconds, the
 * resolution the wrapper's scan timing has: bare seconds under a minute, then
 * minutes and seconds, then hours and minutes. A negative duration, which only
 * a hand-written --scan-seconds can give, prints as bare seconds.
 */
#include "human.h"

#include <inttypes.h>

void print_size(FILE *out, uint64_t bytes) {
    static const char *const units[] = {"B", "KiB", "MiB", "GiB"};
    double f = (double)bytes;
    for (size_t i = 0; i < sizeof units / sizeof units[0]; i++) {
        if (f < 1024.0) {
            fprintf(out, "%.1f %s", f, units[i]);
            return;
        }
        f /= 1024.0;
    }
    fprintf(out, "%.1f TiB", f);
}

void print_duration(FILE *out, int64_t seconds) {
    if (seconds < 60) {
        fprintf(out, "%" PRId64 "s", seconds);
        return;
    }
    int64_t minutes = seconds / 60;
    if (minutes < 60) {
        fprintf(out, "%" PRId64 "m%02" PRId64 "s", minutes, seconds % 60);
        return;
    }
    fprintf(out, "%" PRId64 "h%02" PRId64 "m", minutes / 60, minutes % 60);
}

void print_space(FILE *out, uint64_t logical, uint64_t allocated) {
    print_size(out, allocated);
    fputs(" allocated (", out);
    print_size(out, logical);
    fputs(" logical)", out);
}
