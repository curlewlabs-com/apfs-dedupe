/*
 * Whether the prefilter can walk the scopes it is given. See scopes.c.
 */
#ifndef SCOPES_H
#define SCOPES_H

#include <stddef.h>

enum scope_problem {
    SCOPES_OK,
    SCOPE_NOT_DESCRIBABLE, /* scope: a line of fclones' stdin cannot carry its path */
    SCOPE_UNLISTABLE,      /* scope, error: it cannot be examined or listed */
    SCOPES_ON_TWO_VOLUMES,
    SCOPE_UNRESOLVABLE, /* scope, error: the directories above it cannot be examined */
    SCOPES_OVERLAP,     /* other, scope: one is the other, or inside it */
};

struct scope_check {
    enum scope_problem problem;
    const char *scope; /* as given, or without trailing slashes for the last three */
    const char *other;
    int error;
    /* With SCOPES_OK, the scopes to walk: each once, without trailing slashes
     * ("/" stays), in the order given. */
    char **accepted;
    size_t accepted_count;
};

/* The first problem with the COUNT scopes at SCOPES, which are kept until the run ends. */
struct scope_check check_scopes(char *const *scopes, size_t count);

#endif
