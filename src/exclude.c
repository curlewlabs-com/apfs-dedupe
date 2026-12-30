/*
 * The prefilter's readings of --exclude globs.
 *
 * fclones matches each --exclude glob against the absolute path, with ** as
 * any characters, * and ? as any but '/', and a relative glob anchored at its
 * working directory; on --stdin input it also drops a file whose path plus
 * '/' a pattern matches as a prefix. Rather than re-implement that exactly,
 * the prefilter uses two deliberately one-sided readings, so a mismatch can
 * only cost speed:
 *
 *   prune_matches   SUBSET: a directory it prunes, fclones would skip too.
 *                   Pruning less than fclones only means offering it paths it
 *                   drops.
 *   might_exclude   SUPERSET: every path fclones could exclude, and more. A
 *                   file it flags is never withheld, so a withheld file is one
 *                   fclones would have kept; flagging more only means hashing
 *                   a file the prefilter could have skipped.
 *
 * Characters are Unicode code points, as in the Python prefilter these
 * replace: ? matches one code point, and a byte that is not part of a
 * well-formed UTF-8 sequence counts as one character of its own.
 */
#include "exclude.h"

#include <stdint.h>
#include <string.h>

#include "memory.h"
#include "utf8.h"

/* The length of the character at S, LEN bytes at most (at least 1), and its value in *CODE. */
static size_t char_at(const char *s, size_t len, uint32_t *code) {
    size_t n = utf8_sequence((const unsigned char *)s, len, code);
    if (n == 0) {
        /* A lone surrogate, as Python decodes a byte that is not UTF-8: no
         * well-formed sequence decodes to one. */
        *code = 0xdc00u | (unsigned char)s[0];
        return 1;
    }
    return n;
}

static bool well_formed(const char *s, size_t len) {
    for (size_t i = 0; i < len;) {
        uint32_t code;
        size_t n = utf8_sequence((const unsigned char *)s + i, len - i, &code);
        if (n == 0) {
            return false;
        }
        i += n;
    }
    return true;
}

/*
 * Whether NAME matches PATTERN in full, where * is any run of characters and
 * ? any one character, and every other character stands for itself: what
 * fnmatch.fnmatchcase does with a pattern that has no set or escape.
 */
static bool wildcard_match(const struct path *pattern, const char *name, size_t name_len) {
    const char *p = pattern->bytes;
    size_t plen = pattern->len, pi = 0, si = 0;
    size_t star = SIZE_MAX, star_s = 0;
    while (si < name_len) {
        if (pi < plen) {
            uint32_t pc, sc;
            size_t pn = char_at(p + pi, plen - pi, &pc);
            if (pc == '*') {
                star = pi + pn;
                star_s = si;
                pi += pn;
                continue;
            }
            size_t sn = char_at(name + si, name_len - si, &sc);
            if (pc == '?' || pc == sc) {
                pi += pn;
                si += sn;
                continue;
            }
        }
        if (star == SIZE_MAX) {
            return false;
        }
        uint32_t skipped;
        star_s += char_at(name + star_s, name_len - star_s, &skipped);
        si = star_s;
        pi = star;
    }
    while (pi < plen && p[pi] == '*') {
        pi++;
    }
    return pi == plen;
}

/*
 * A prune rule comes from a pattern of the one shape that names whole
 * directories, ** /a/b/ ** written without the spaces, where each segment is
 * literal or uses only * and ?, and is matched within one component: the
 * narrower reading, so the result stays a subset of what fclones excludes.
 */
static bool prune_segment(const char *s, size_t len) {
    if (len == 0 || (len == 2 && s[0] == '*' && s[1] == '*')) {
        return false;
    }
    for (size_t i = 0; i < len; i++) {
        if (memchr("[]{}\\", s[i], 5) != NULL) {
            return false;
        }
    }
    return true;
}

static void add_prune_rule(struct excludes *x, size_t *segment_count, const char *glob) {
    size_t len = strlen(glob);
    if (len < 3 || memcmp(glob, "**/", 3) != 0 || memcmp(glob + len - 3, "/**", 3) != 0) {
        return;
    }
    /* What is between the two, as Python's glob[3:-3] gives it: nothing when they overlap. */
    const char *middle = glob + 3;
    size_t middle_len = len >= 6 ? len - 6 : 0;
    size_t first = *segment_count;
    for (size_t start = 0;;) {
        const char *slash = memchr(middle + start, '/', middle_len - start);
        size_t end = slash != NULL ? (size_t)(slash - middle) : middle_len;
        if (!prune_segment(middle + start, end - start)) {
            *segment_count = first;
            return;
        }
        x->segments = grow_array(x->segments, *segment_count + 1, sizeof *x->segments);
        x->segments[(*segment_count)++] = (struct path){middle + start, end - start};
        if (slash == NULL) {
            break;
        }
        start = end + 1;
    }
    x->rule_ends = grow_array(x->rule_ends, x->rule_count + 1, sizeof *x->rule_ends);
    x->rule_ends[x->rule_count++] = *segment_count;
}

/*
 * A pattern's literal chunks: its text split at each wildcard construct
 * ([...], {...}, *, ?, an escape and the character it escapes). Any string
 * the glob matches, under any reading of those constructs and any anchoring,
 * contains these chunks in this order.
 */
static void add_chunks(struct excludes *x, size_t *chunk_count, const char *glob) {
    size_t len = strlen(glob);
    bool dead = false;
    size_t start = 0;
    for (size_t i = 0; i <= len;) {
        char c = i < len ? glob[i] : '\0';
        if (c != '\0' && strchr("\\*?[{", c) == NULL) {
            i++;
            continue;
        }
        if (i > start) {
            /* A chunk with a byte that is not UTF-8 never occurs in a path
             * the prefilter can offer, which is all UTF-8. */
            dead = dead || !well_formed(glob + start, i - start);
            x->chunks = grow_array(x->chunks, *chunk_count + 1, sizeof *x->chunks);
            x->chunks[(*chunk_count)++] = (struct path){glob + start, i - start};
        }
        if (c == '\0') {
            break;
        }
        if (c == '\\') {
            i++;
            if (i < len) {
                uint32_t code;
                i += char_at(glob + i, len - i, &code);
            }
        } else if (c == '[' || c == '{') {
            const char *close = strchr(glob + i + 1, c == '[' ? ']' : '}');
            i = close == NULL ? len : (size_t)(close - glob) + 1;
        } else {
            i++;
        }
        start = i;
    }
    if (dead) {
        /* An impossible chunk: the pattern can match nothing offered. */
        x->chunks = grow_array(x->chunks, *chunk_count + 1, sizeof *x->chunks);
        x->chunks[(*chunk_count)++] = (struct path){NULL, 0};
    }
    x->pattern_ends = grow_array(x->pattern_ends, x->pattern_count + 1, sizeof *x->pattern_ends);
    x->pattern_ends[x->pattern_count++] = *chunk_count;
}

void excludes_init(struct excludes *x, char *const *globs, size_t count) {
    *x = (struct excludes){0};
    size_t segment_count = 0, chunk_count = 0;
    for (size_t i = 0; i < count; i++) {
        add_prune_rule(x, &segment_count, globs[i]);
        add_chunks(x, &chunk_count, globs[i]);
    }
}

bool exclude_unread(const char *glob) {
    for (const char *p = glob; *p != '\0'; p++) {
        if (strchr("?*+@!", *p) != NULL && p[1] == '(') {
            return true;
        }
        if (*p == '{') {
            for (const char *q = p + 1; *q != '\0' && *q != '}'; q++) {
                if (*q == '{' || *q == '[' || *q == '\\') {
                    return true;
                }
            }
        }
    }
    return false;
}

/*
 * A rule of N segments matches the last N components of PATH, which must
 * have more than N components (so a rule never matches the root's own
 * components).
 */
bool prune_matches(const struct excludes *x, const char *path, size_t len) {
    size_t parts = 1;
    for (size_t i = 0; i < len; i++) {
        parts += path[i] == '/';
    }
    size_t first = 0;
    for (size_t r = 0; r < x->rule_count; first = x->rule_ends[r++]) {
        size_t n = x->rule_ends[r] - first;
        if (parts <= n) {
            continue;
        }
        bool all = true;
        size_t end = len;
        for (size_t s = n; s-- > 0 && all;) {
            size_t start = end;
            while (start > 0 && path[start - 1] != '/') {
                start--;
            }
            all = wildcard_match(&x->segments[first + s], path + start, end - start);
            end = start - 1;
        }
        if (all) {
            return true;
        }
    }
    return false;
}

/*
 * True for a path that contains each of some pattern's literal chunks in
 * order. That ignores where a wildcard may match and where a pattern is
 * anchored, so it covers fclones' rules whatever their details, and it is
 * linear in the path. The path is tried with a '/' appended too, for fclones'
 * prefix test on --stdin input.
 */
bool might_exclude(const struct excludes *x, const char *path, size_t len) {
    size_t first = 0;
    for (size_t p = 0; p < x->pattern_count; first = x->pattern_ends[p++]) {
        size_t at = 0;
        bool all = true;
        for (size_t c = first; c < x->pattern_ends[p] && all; c++) {
            const struct path *k = &x->chunks[c];
            if (k->bytes == NULL) {
                all = false;
                break;
            }
            /*
             * The first occurrence in PATH plus '/', without building it: one
             * inside PATH starts before the one that takes the '/', which is
             * there only if the chunk ends in '/' and PATH in the rest of it.
             */
            const char *found = at <= len ? memmem(path + at, len - at, k->bytes, k->len) : NULL;
            if (found != NULL) {
                at = (size_t)(found - path) + k->len;
            } else if (k->bytes[k->len - 1] == '/' && at + k->len - 1 <= len &&
                       memcmp(path + len - (k->len - 1), k->bytes, k->len - 1) == 0) {
                at = len + 1;
            } else {
                all = false;
            }
        }
        if (all) {
            return true;
        }
    }
    return false;
}
