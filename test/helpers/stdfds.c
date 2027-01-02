/*
 * Test-only: stdfds COMMAND [ARG...] runs COMMAND with only descriptors 0, 1
 * and 2 open, whatever its caller left open above them, so a case that lists
 * a process's descriptors lists only those the process was meant to have. A
 * CI runner can hand the suite some, and a POSIX shell cannot close one above
 * 9. If it cannot list its own descriptors it says so and runs nothing.
 */
#include <errno.h>
#include <libproc.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        fputs("usage: stdfds COMMAND [ARG...]\n", stderr);
        return 2;
    }
    /* Listed again until none is left above 2, in case one list does not hold them all. */
    struct proc_fdinfo fds[64];
    bool closed = true;
    while (closed) {
        errno = 0;
        int size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
        if (size <= 0 && errno != 0) {
            perror("stdfds: cannot list its descriptors");
            return 1;
        }
        closed = false;
        for (int i = 0; i < size / (int)sizeof fds[0]; i++) {
            if (fds[i].proc_fd > STDERR_FILENO) {
                close(fds[i].proc_fd);
                closed = true;
            }
        }
    }
    execvp(argv[1], argv + 1);
    fprintf(stderr, "stdfds: cannot run %s: %s\n", argv[1], strerror(errno));
    return 127;
}
