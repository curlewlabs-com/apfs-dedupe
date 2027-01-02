/*
 * Test-only: what the libraries in test/inject share. A test changes what a
 * library does by writing files in one directory, which the environment
 * variable INJECT_STATE names. A library reads its files at each call it
 * replaces, so a test, or its hook, can change them while the engine runs.
 * Each library's header comment lists the files it reads; a file that is
 * absent leaves the call as it is, and without INJECT_STATE a library changes
 * nothing.
 *
 * The hook, for the libraries that offer one: the files
 *
 *   hook-on  names of replaced functions, one per line
 *   hook     a shell script
 *
 * make each call to a function named in hook-on run
 * "/bin/sh hook before|after FUNCTION N NAME" just before and just after the
 * real call. N counts that function's calls from 1, whether or not they are
 * hooked, and NAME is the call's path or name argument. With two libraries
 * loaded, each one's reads of its own state files go through the other's
 * replaced open and read, so a case that counts those two calls with another
 * library loaded counts the state reads as well. The script runs with
 * the engine's environment, INJECT_STATE included, and stdio on /dev/null,
 * and the call waits for it. A script that does not exit 0 stops the engine
 * with abort(), so a hook whose action failed cannot let a test pass.
 *
 * The libraries are the engine's alone: each removes DYLD_INSERT_LIBRARIES
 * from the environment as it starts, so no program the engine starts or
 * becomes, a hook's shell included, loads them. With System Integrity
 * Protection on, /bin/sh would drop the variable anyway; with it off, a
 * shell given a library and INJECT_STATE makes its own calls into the
 * library, and is killed.
 *
 * The bound, for every library: the file alarm, a number of seconds, is read
 * once as the library starts, and the engine gets SIGALRM, which ends it,
 * that long after. A test whose engine could wait for ever if the code under
 * test regressed sets it, so the case fails instead of hanging the suite;
 * the bound ends with the engine, and nothing is left to cancel.
 */
#ifndef INJECT_H
#define INJECT_H

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/*
 * The sanitizers' runtime makes calls while it starts, before it can take
 * calls into the functions it intercepts, which reading a state file makes; a
 * library that replaced one of those calls and read its state then had the
 * process killed. So a library changes nothing until its own initializer has
 * run, which dyld runs before the engine's main and, as the sanitizer build
 * shows, after those calls.
 */
static bool inject_started;

/*
 * Reads the state file NAME into BUF, NUL-terminated, and returns true; or
 * returns false if there is no state directory or no such file. A file that
 * does not fit is a mistake in the test, which stops here. errno is left as
 * it was: the engine clears it before some of the calls the libraries
 * replace and reads it after them, so a state file that is absent must not
 * show through as their error.
 */
static inline bool read_state(const char *name, char *buf, size_t size) {
    const char *dir = getenv("INJECT_STATE");
    if (!inject_started || dir == NULL) {
        return false;
    }
    char path[1024];
    if (snprintf(path, sizeof path, "%s/%s", dir, name) >= (int)sizeof path) {
        abort();
    }
    int saved = errno;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        errno = saved;
        return false;
    }
    ssize_t n = read(fd, buf, size);
    close(fd);
    if (n < 0 || (size_t)n >= size) {
        abort();
    }
    buf[n] = '\0';
    errno = saved;
    return true;
}

/* Whether the state file NAME holds LINE as one of its lines. */
static inline bool state_has_line(const char *name, const char *line) {
    char lines[8192];
    if (!read_state(name, lines, sizeof lines)) {
        return false;
    }
    size_t len = strlen(line);
    for (const char *p = lines; *p != '\0';) {
        const char *end = strchr(p, '\n');
        size_t n = end == NULL ? strlen(p) : (size_t)(end - p);
        if (n == len && memcmp(p, line, len) == 0) {
            return true;
        }
        p += n + (end != NULL);
    }
    return false;
}

/* Whether the state file NAME is there, whatever it holds. */
static inline bool state_present(const char *name) {
    const char *dir = getenv("INJECT_STATE");
    char path[1024];
    if (!inject_started || dir == NULL ||
        snprintf(path, sizeof path, "%s/%s", dir, name) >= (int)sizeof path) {
        return false;
    }
    int saved = errno;
    bool present = access(path, F_OK) == 0;
    errno = saved;
    return present;
}

/* Reads the state file NAME as a decimal number into *VALUE; false if it is absent. */
static inline bool state_number(const char *name, long long *value) {
    char text[32];
    if (!read_state(name, text, sizeof text)) {
        return false;
    }
    *value = strtoll(text, NULL, 10);
    return true;
}

__attribute__((constructor)) static void inject_start(void) {
    inject_started = true;
    unsetenv("DYLD_INSERT_LIBRARIES");
    long long seconds;
    if (state_number("alarm", &seconds)) {
        alarm((unsigned)seconds);
    }
}

_Noreturn static inline void hook_failed(const char *when, const char *function, const char *n) {
    char line[256];
    int len =
        snprintf(line, sizeof line, "inject: the hook failed %s %s call %s\n", when, function, n);
    if (len > 0) {
        write(STDERR_FILENO, line, (size_t)len < sizeof line ? (size_t)len : sizeof line - 1);
    }
    abort();
}

/*
 * Runs the hook for call N of FUNCTION, WHEN "before" or "after" it, if
 * hook-on names FUNCTION. While a hook runs, the calls the spawn itself makes
 * are passed through: *RUNNING says one is in progress.
 */
static inline void run_hook(const char *when, const char *function, unsigned long n,
                            const char *name, bool *running) {
    if (*running || !state_has_line("hook-on", function)) {
        return;
    }
    *running = true;
    const char *dir = getenv("INJECT_STATE");
    char count[32];
    snprintf(count, sizeof count, "%lu", n);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    char script[1024];
    if (snprintf(script, sizeof script, "%s/hook", dir) >= (int)sizeof script) {
        abort();
    }
    /* posix_spawn takes its arguments as char *, and does not write them. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcast-qual"
    char *argv[] = {"sh", script, (char *)when, (char *)function, count, (char *)name, NULL};
#pragma clang diagnostic pop
    pid_t pid;
    int status;
    if (posix_spawn(&pid, "/bin/sh", &actions, NULL, argv, environ) != 0 ||
        waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        hook_failed(when, function, count);
    }
    posix_spawn_file_actions_destroy(&actions);
    *running = false;
}

#endif
