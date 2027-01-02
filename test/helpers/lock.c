/*
 * Test-only: lock PATH is a second process holding an exclusive flock on
 * PATH, a file or a directory, as another apply holds its work directory, a
 * run holds fclones' cache directory, or fclones run by hand holds its db.
 *
 * Once it holds the lock it writes "held" and a newline to standard output,
 * and it keeps the lock until standard input reaches end of file, so a test
 * gives it a pipe or a fifo for each and needs no sleep and no timeout.
 */
#include <fcntl.h>
#include <stdio.h>
#include <sys/file.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2) {
        fputs("usage: lock PATH\n", stderr);
        return 2;
    }
    int fd = open(argv[1], O_RDONLY);
    if (fd < 0 || flock(fd, LOCK_EX) != 0) {
        perror(argv[1]);
        return 1;
    }
    puts("held");
    fflush(stdout);
    char c;
    while (read(STDIN_FILENO, &c, 1) > 0) {
    }
    return 0;
}
