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
 */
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
         * Those its caller left open too: a CI runner can hand the suite some.
         * The ones it holds, not every number up to the limit, which can be
         * unlimited; listed again until none is left, in case one list does
         * not hold them all.
         */
        struct proc_fdinfo open_fds[64];
        bool closed = true;
        while (closed) {
            int size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, open_fds, sizeof open_fds);
            closed = false;
            for (int i = 0; i < size / (int)sizeof open_fds[0]; i++) {
                if (open_fds[i].proc_fd != STDOUT_FILENO) {
                    close(open_fds[i].proc_fd);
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
