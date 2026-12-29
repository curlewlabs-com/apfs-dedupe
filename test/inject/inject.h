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
 * hooked, and NAME is the call's path or name argument. The script runs with
 * the engine's environment less its DYLD_ variables, INJECT_STATE included,
 * and stdio on /dev/null, and the call waits for it. A script that does not exit 0 stops the engine
 * with abort(), so a hook whose action failed cannot let a test pass.
 */
#ifndef INJECT_H
#define INJECT_H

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
 * The sanitizers' runtime makes calls a library replaces, sysctlbyname among
 * them, while it starts, before it can take calls into the functions it
 * intercepts, which reading a state file makes; the process was killed. So a
 * library changes nothing until its own initializer has run, which dyld runs
 * before the engine's main and, as the sanitizer build shows, after those
 * calls.
 */
static bool inject_started;

__attribute__((constructor)) static void inject_start(void) { inject_started = true; }

/*
 * Reads the state file NAME into BUF, NUL-terminated, and returns true; or
 * returns false if there is no state directory or no such file. A file that
 * does not fit is a mistake in the test, which stops here.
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
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    ssize_t n = read(fd, buf, size);
    close(fd);
    if (n < 0 || (size_t)n >= size) {
        abort();
    }
    buf[n] = '\0';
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

static inline void hook_failed(const char *when, const char *function, const char *n) {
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

    size_t vars = 0;
    while (environ[vars] != NULL) {
        vars++;
    }
    char **env = calloc(vars + 1, sizeof *env);
    if (env == NULL) {
        abort();
    }
    size_t kept = 0;
    for (size_t i = 0; i < vars; i++) {
        if (strncmp(environ[i], "DYLD_", 5) != 0) {
            env[kept++] = environ[i];
        }
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    char script[1024];
    if (snprintf(script, sizeof script, "%s/hook", dir) >= (int)sizeof script) {
        abort();
    }
    char *argv[] = {"sh", script, (char *)when, (char *)function, count, (char *)name, NULL};
    pid_t pid;
    int status;
    if (posix_spawn(&pid, "/bin/sh", &actions, NULL, argv, env) != 0 ||
        waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        hook_failed(when, function, count);
    }
    posix_spawn_file_actions_destroy(&actions);
    free(env);
    *running = false;
}

#endif
