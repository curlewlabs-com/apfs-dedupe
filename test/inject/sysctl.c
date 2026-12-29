/*
 * Test-only: loaded into the engine with DYLD_INSERT_LIBRARIES, answers the
 * engine's sysctlbyname calls as another Mac would, so a test can give it a
 * chip with any number of efficiency cores, or any macOS version.
 *
 * State, in the directory INJECT_STATE names (see inject.h):
 *
 *   sysctl   one "name=value" per line. A name listed with a value is
 *            answered with it: as a 32-bit integer when the caller's buffer
 *            holds exactly one and the value is a decimal number, otherwise
 *            as a NUL-terminated string. A name listed with nothing after
 *            the "=" does not exist (ENOENT). Any other name gets the real
 *            answer.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

#include "inject.h"

static bool decimal(const char *s) {
    if (*s == '-') {
        s++;
    }
    if (*s == '\0') {
        return false;
    }
    for (; *s != '\0'; s++) {
        if (*s < '0' || *s > '9') {
            return false;
        }
    }
    return true;
}

static int answer(const char *value, void *old, size_t *oldlen) {
    if (*value == '\0') {
        errno = ENOENT;
        return -1;
    }
    if (*oldlen == sizeof(int32_t) && decimal(value)) {
        int32_t n = (int32_t)strtol(value, NULL, 10);
        memcpy(old, &n, sizeof n);
        return 0;
    }
    size_t need = strlen(value) + 1;
    if (need > *oldlen) {
        errno = ENOMEM;
        return -1;
    }
    memcpy(old, value, need);
    *oldlen = need;
    return 0;
}

static int sysctlbyname_as_listed(const char *name, void *old, size_t *oldlen, void *new,
                                  size_t newlen) {
    char lines[4096];
    if (old != NULL && oldlen != NULL && new == NULL && read_state("sysctl", lines, sizeof lines)) {
        size_t name_len = strlen(name);
        for (char *line = strtok(lines, "\n"); line != NULL; line = strtok(NULL, "\n")) {
            if (strncmp(line, name, name_len) == 0 && line[name_len] == '=') {
                return answer(line + name_len + 1, old, oldlen);
            }
        }
    }
    return sysctlbyname(name, old, oldlen, new, newlen);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    int (*replacement)(const char *, void *, size_t *, void *, size_t);
    int (*replacee)(const char *, void *, size_t *, void *, size_t);
} interpose_sysctlbyname = {sysctlbyname_as_listed, sysctlbyname};
