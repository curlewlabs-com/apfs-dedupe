/*
 * Test-only: writer MODE [PATH] is a second process that writes, or could,
 * for the writer scan to find:
 *
 *   hold PATH   holds PATH open for writing (O_WRONLY | O_APPEND)
 *   map PATH    maps PATH shared and writable, then closes its descriptor
 *   bare PATH   as map, then closes every descriptor it has, so its list is
 *               empty and only its memory map shows the file
 *   read PATH   holds PATH open for reading only, which writes nothing
 *   append PATH as hold, and writes NEW through its descriptor as it leaves
 *   scribble PATH
 *               as map, and writes NEW over the first bytes through its
 *               mapping as it leaves
 *
 * When it is in place it writes its pid and a newline to standard output, and
 * it stays until standard input reaches end of file, so a test gives it a
 * pipe or a fifo for each and needs no sleep and no timeout. The two that
 * write as they leave show where a writer's data lands once a run is done
 * with the file it held. With no
 * descriptors, bare stays until it is sent SIGTERM; it closes standard output
 * last, so the end of its output says every descriptor is closed.
 *
 * Bare closes every descriptor its process holds, whatever opened it, not
 * only the three it was started with: the suite's caller can leave some open
 * (a CI runner hands the suite some), and on the macOS 15 runner one is open
 * in the process that neither the suite gave it nor the writer opened. If it
 * cannot list them it says so and exits, so a failed listing never reads as
 * an empty one.
 */
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static bool is(const char *mode, const char *name) { return strcmp(mode, name) == 0; }

int main(int argc, char **argv) {
    int held = -1;
    char *mapped = MAP_FAILED;
    if (argc == 3 && (is(argv[1], "hold") || is(argv[1], "append"))) {
        held = open(argv[2], O_WRONLY | O_APPEND);
        if (held < 0) {
            perror(argv[2]);
            return 1;
        }
    } else if (argc == 3 &&
               (is(argv[1], "map") || is(argv[1], "bare") || is(argv[1], "scribble"))) {
        int fd = open(argv[2], O_RDWR);
        if (fd < 0 ||
            (mapped = mmap(NULL, 3, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)) == MAP_FAILED ||
            close(fd) != 0) {
            perror(argv[2]);
            return 1;
        }
    } else if (argc == 3 && strcmp(argv[1], "read") == 0) {
        if (open(argv[2], O_RDONLY) < 0) {
            perror(argv[2]);
            return 1;
        }
    } else {
        fputs("usage: writer hold|map|bare|read|append|scribble PATH\n", stderr);
        return 2;
    }
    printf("%d\n", (int)getpid());
    fflush(stdout);
    if (strcmp(argv[1], "bare") == 0) {
        /*
         * Listed again until only standard output is left, in case one list
         * does not hold them all. Standard output is open throughout, so an
         * empty list is a failed one, whatever errno says.
         *
         * The listings stop at 16, where two are enough when the first holds
         * every descriptor: something in the process that kept opening one
         * again would keep the loop going until the CI job's time ran out,
         * and the bound leaves that descriptor open for the case's lsof to
         * name instead.
         */
        struct proc_fdinfo fds[64];
        bool closed = true;
        for (int listings = 0; closed && listings < 16; listings++) {
            errno = 0;
            int size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
            if (size <= 0) {
                fprintf(stderr, "writer: cannot list its descriptors: %s\n", strerror(errno));
                return 1;
            }
            closed = false;
            for (int i = 0; i < size / (int)sizeof fds[0]; i++) {
                if (fds[i].proc_fd != STDOUT_FILENO) {
                    close(fds[i].proc_fd);
                    closed = true;
                }
            }
        }
        close(STDOUT_FILENO);
        for (;;) {
            pause();
        }
    }
    char c;
    while (read(STDIN_FILENO, &c, 1) > 0) {
    }
    if (is(argv[1], "append") && write(held, "NEW", 3) != 3) {
        perror(argv[2]);
        return 1;
    }
    if (is(argv[1], "scribble")) {
        memcpy(mapped, "NEW", 3);
        if (msync(mapped, 3, MS_SYNC) != 0) {
            perror(argv[2]);
            return 1;
        }
    }
    return 0;
}
