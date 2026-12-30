/*
 * Test-only: writer MODE [PATH] is a second process that writes, or could,
 * for the writer scan to find:
 *
 *   hold PATH   holds PATH open for writing (O_WRONLY | O_APPEND)
 *   map PATH    maps PATH shared and writable, then closes its descriptor
 *   bare PATH   as map, then closes every descriptor it has, so its list is
 *               empty and only its memory map shows the file
 *   read PATH   holds PATH open for reading only, which writes nothing
 *
 * When it is in place it writes its pid and a newline to standard output, and
 * it stays until standard input reaches end of file, so a test gives it a
 * pipe or a fifo for each and needs no sleep and no timeout. With no
 * descriptors, bare stays until it is sent SIGTERM; it closes standard output
 * last, so the end of its output says every descriptor is closed.
 */
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "hold") == 0) {
        if (open(argv[2], O_WRONLY | O_APPEND) < 0) {
            perror(argv[2]);
            return 1;
        }
    } else if (argc == 3 && (strcmp(argv[1], "map") == 0 || strcmp(argv[1], "bare") == 0)) {
        int fd = open(argv[2], O_RDWR);
        if (fd < 0 || mmap(NULL, 1, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) == MAP_FAILED ||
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
        fputs("usage: writer hold|map|bare|read PATH\n", stderr);
        return 2;
    }
    printf("%d\n", (int)getpid());
    fflush(stdout);
    if (strcmp(argv[1], "bare") == 0) {
        close(STDIN_FILENO);
        close(STDERR_FILENO);
        close(STDOUT_FILENO);
        for (;;) {
            pause();
        }
    }
    char c;
    while (read(STDIN_FILENO, &c, 1) > 0) {
    }
    return 0;
}
