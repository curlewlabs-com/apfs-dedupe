/*
 * The symbolic name of an errno value.
 */
#ifndef ERRNO_NAME_H
#define ERRNO_NAME_H

/* "EPERM" for EPERM, and so on; "unknown error" for a value with no name. */
const char *errno_name(int error);

#endif
