/*
 * What the engine asks of the machine it runs on, each through one sysctl,
 * which is also where a test supplies another machine's answer.
 *
 * Worker count: the scheduled run is a background job, which macOS keeps on
 * the efficiency cores, so more threads than those would only wait on each
 * other, and a run started by hand stays out of the way of whatever else the
 * Mac is doing. hw.perflevel0 is the fastest level, so the last one is the
 * slowest whatever number of levels a chip has. A Mac with one level, or a
 * release without the sysctl, has no efficiency cores and gets one thread.
 *
 * macOS version: kern.osproductversion, such as "15.4.1" or "26.0". The
 * apply refuses a release before 15, where clonefile ignores
 * CLONE_NOFOLLOW_ANY, so a version that cannot be read counts as too old.
 *
 * The clock: CLOCK_UPTIME_RAW is mach_absolute_time, the clock Python's
 * time.monotonic reads on macOS, so an interval the engine measures means what
 * it meant in lib/apply.py. Reading it in one place leaves a test one call,
 * clock_gettime_nsec_np, to replace to move time.
 */
#include "machine.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>

static bool sysctl_int32(const char *name, int32_t *value) {
    size_t size = sizeof *value;
    return sysctlbyname(name, value, &size, NULL, 0) == 0;
}

int inspect_workers(void) {
    int32_t levels;
    if (!sysctl_int32("hw.nperflevels", &levels) || levels < 2) {
        return 1;
    }
    char name[64];
    snprintf(name, sizeof name, "hw.perflevel%d.logicalcpu", (int)levels - 1);
    int32_t cpus;
    if (!sysctl_int32(name, &cpus) || cpus < 1) {
        return 1;
    }
    return (int)cpus;
}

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
