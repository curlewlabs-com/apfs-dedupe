/*
 * What the engine asks of the machine it runs on.
 */
#ifndef MACHINE_H
#define MACHINE_H

/* How many threads should read the disk: one per efficiency core, or 1. */
int inspect_workers(void);

/* The macOS major version, such as 15 or 26, or -1 if it cannot be read. */
int macos_major(void);

#endif
