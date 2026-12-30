/*
 * What the engine asks of the machine it runs on: the macOS version and the
 * clock.
 *
 * macOS version: kern.osproductversion, such as "15.4.1" or "26.0", through
 * one sysctl, which is also where a test supplies another machine's answer.
 * The apply refuses a release before 15, where clonefile ignores
 * CLONE_NOFOLLOW_ANY, so a version that cannot be read counts as too old.
 *
 * The clock: CLOCK_UPTIME_RAW is mach_absolute_time, the clock Python's
 * time.monotonic reads on macOS, so an interval the engine measures means what
 * it meant in lib/apply.py. Reading it in one place leaves a test one call,
 * clock_gettime_nsec_np, to replace to move time.
 */
#include "machine.h"

#include <stdint.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>

int macos_major(void) {
    char version[256];
    size_t size = sizeof version;
    if (sysctlbyname("kern.osproductversion", version, &size, NULL, 0) != 0) {
        return -1;
    }
    size_t len = strnlen(version, size);
    int major = 0;
    size_t i = 0;
    while (i < len && version[i] >= '0' && version[i] <= '9') {
        if (major > 9999) {
            return -1;
        }
        major = major * 10 + (version[i] - '0');
        i++;
    }
    if (i == 0 || (i < len && version[i] != '.')) {
        return -1;
    }
    return major;
}

uint64_t monotonic_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
