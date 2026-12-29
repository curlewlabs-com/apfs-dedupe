/*
 * Reading the apply's input: fclones' JSON report on standard input, and the
 * prefilter's shared-groups file, merged into one list of groups.
 *
 * From the report it takes groups[].files, groups[].file_len and
 * header.stats.redundant_file_size and redundant_file_count; from the shared
 * file, withheld and groups[] in the same form. Any other member is skipped,
 * so a newer fclones that adds one is still read. A member it takes that
 * appears twice, or has a value of another type, is refused: fclones and the
 * prefilter never write either, and taking the first or the last would be a
 * guess. A report path is in fclones' escaping (decode_fclones_path); a path
 * in the shared file is the name's bytes as they are. A path holding a NUL
 * is refused, since no file has one and a system call would read a shorter
 * name than the report gave.
 *
 * The merge: fclones hashed only the file each prefilter set offered it, so
 * the set's other files join the first group in report order that holds the
 * offered file, after the group's own files, in the order of the files that
 * matched. A set whose offered file is in no group of two or more forms a
 * group of its own, after the report's, in the shared file's order. A file
 * offered by two sets is refused, as the prefilter writes each file once.
 * Membership is the prefilter's claim that the files are identical; the apply
 * still maps each one and compares bytes before changing anything.
 */
#include "report.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "failure.h"
#include "json.h"
#include "memory.h"
#include "quote.h"

/* Files and the groups over them, as read, before the merge. */
struct list {
    struct path *files;
    size_t file_count, file_cap;
    struct group *groups;
    size_t group_count, group_cap;
};

static void add_file(struct list *l, struct path p) {
    if (l->file_count == l->file_cap) {
        l->file_cap = l->file_cap == 0 ? 256 : l->file_cap * 2;
        l->files = grow_array(l->files, l->file_cap, sizeof *l->files);
    }
    l->files[l->file_count++] = p;
}

static void add_group(struct list *l, struct group g) {
    if (l->group_count == l->group_cap) {
        l->group_cap = l->group_cap == 0 ? 64 : l->group_cap * 2;
        l->groups = grow_array(l->groups, l->group_cap, sizeof *l->groups);
    }
    l->groups[l->group_count++] = g;
}

/* The offset of the opening quote of P, a string read from J. */
static size_t offset_of(const struct json *j, const struct path *p) {
    return (size_t)(p->bytes - j->buf) - 1;
}

/* Fails on KEY if *SEEN says it was read before, else marks it read. */
static bool first_time(struct json *j, const struct path *key, bool *seen) {
    if (*seen) {
        return json_fail(j, offset_of(j, key), "duplicate member");
    }
    *seen = true;
    return true;
}

static int hex_value(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

/*
 * Undoes fclones' escaping of a path, in place, or returns why it cannot.
 * fclones writes a name through STFU-8's byte encoder: \\, \t, \n and \r, and
 * \xHH for any other byte it escapes, which can be one outside ASCII. The
 * Python engine read the hex in either case, and so does this. Reading the
 * name without undoing this would inspect a different path from the one
 * fclones hashed.
 */
static const char *decode_fclones_path(struct path *p) {
    char *s = (char *)p->bytes;
    size_t w = 0;
    size_t r = 0;
    while (r < p->len) {
        if (s[r] != '\\') {
            s[w++] = s[r++];
            continue;
        }
        char e = r + 1 < p->len ? s[r + 1] : '\0';
        if (e == '\\' || e == 't' || e == 'n' || e == 'r') {
            s[w++] = e == '\\' ? '\\' : e == 't' ? '\t' : e == 'n' ? '\n' : '\r';
            r += 2;
        } else if (e == 'x' && r + 3 < p->len && hex_value(s[r + 2]) >= 0 &&
                   hex_value(s[r + 3]) >= 0) {
            s[w++] = (char)(hex_value(s[r + 2]) << 4 | hex_value(s[r + 3]));
            r += 4;
        } else {
            return "invalid fclones path escape";
        }
    }
    s[w] = '\0';
    p->len = w;
    if (memchr(s, '\0', w) != NULL) {
        return "NUL in fclones path";
    }
    return NULL;
}

/* Reads an array of paths, in fclones' escaping if FCLONES, into L. */
static bool read_files(struct json *j, struct list *l, bool fclones) {
    bool more;
    if (!json_open(j, '[')) {
        return false;
    }
    for (size_t i = 0; json_more(j, ']', i, &more) && more; i++) {
        struct path p;
        if (!json_string(j, &p)) {
            return false;
        }
        size_t at = offset_of(j, &p);
        const char *why = NULL;
        if (fclones) {
            why = decode_fclones_path(&p);
        } else if (memchr(p.bytes, '\0', p.len) != NULL) {
            why = "NUL in a file name";
        }
        if (why != NULL) {
            return json_fail(j, at, why);
        }
        add_file(l, p);
    }
    return j->error == NULL;
}

/* Reads one group object into L, its paths in fclones' escaping if FCLONES. */
static bool read_group(struct json *j, struct list *l, bool fclones) {
    struct group g = {.first = l->file_count};
    bool seen_files = false, seen_len = false, more;
    if (!json_open(j, '{')) {
        return false;
    }
    size_t start = j->pos - 1;
    for (size_t i = 0; json_more(j, '}', i, &more) && more; i++) {
        struct path key;
        if (!json_key(j, &key)) {
            return false;
        }
        if (json_key_is(&key, "files")) {
            if (!first_time(j, &key, &seen_files) || !read_files(j, l, fclones)) {
                return false;
            }
        } else if (json_key_is(&key, "file_len")) {
            if (!first_time(j, &key, &seen_len) || !json_uint(j, &g.file_len)) {
                return false;
            }
        } else if (!json_skip(j)) {
            return false;
        }
    }
    if (j->error != NULL) {
        return false;
    }
    /* The Python engine took a report group without files as empty, and failed on such a shared
     * one. */
    if (!fclones && !seen_files) {
        return json_fail(j, start, "a group has no \"files\"");
    }
    g.count = l->file_count - g.first;
    add_group(l, g);
    return true;
}

static bool read_groups(struct json *j, struct list *l, bool fclones) {
    bool more;
    if (!json_open(j, '[')) {
        return false;
    }
    for (size_t i = 0; json_more(j, ']', i, &more) && more; i++) {
        if (!read_group(j, l, fclones)) {
            return false;
        }
    }
    return j->error == NULL;
}

static bool read_stats(struct json *j, struct report *r) {
    bool more;
    if (!json_open(j, '{')) {
        return false;
    }
    for (size_t i = 0; json_more(j, '}', i, &more) && more; i++) {
        struct path key;
        if (!json_key(j, &key)) {
            return false;
        }
        bool ok;
        if (json_key_is(&key, "redundant_file_size")) {
            ok = first_time(j, &key, &r->has_found_size) && json_uint(j, &r->found_size);
        } else if (json_key_is(&key, "redundant_file_count")) {
            ok = first_time(j, &key, &r->has_found_count) && json_uint(j, &r->found_count);
        } else {
            ok = json_skip(j);
        }
        if (!ok) {
            return false;
        }
    }
    return j->error == NULL;
}

static bool read_header(struct json *j, struct report *r) {
    bool seen_stats = false, more;
    if (!json_open(j, '{')) {
        return false;
    }
    for (size_t i = 0; json_more(j, '}', i, &more) && more; i++) {
        struct path key;
        if (!json_key(j, &key)) {
            return false;
        }
        bool ok = json_key_is(&key, "stats") ? first_time(j, &key, &seen_stats) && read_stats(j, r)
                                             : json_skip(j);
        if (!ok) {
            return false;
        }
    }
    return j->error == NULL;
}

static bool read_fclones(struct json *j, struct report *r, struct list *l) {
    bool seen_header = false, seen_groups = false, more;
    if (!json_open(j, '{')) {
        return false;
    }
    for (size_t i = 0; json_more(j, '}', i, &more) && more; i++) {
        struct path key;
        if (!json_key(j, &key)) {
            return false;
        }
        bool ok;
        if (json_key_is(&key, "header")) {
            ok = first_time(j, &key, &seen_header) && read_header(j, r);
        } else if (json_key_is(&key, "groups")) {
            ok = first_time(j, &key, &seen_groups) && read_groups(j, l, true);
        } else {
            ok = json_skip(j);
        }
        if (!ok) {
            return false;
        }
    }
    return j->error == NULL && json_end(j);
}

static bool read_shared(struct json *j, struct report *r, struct list *l) {
    bool seen_withheld = false, seen_groups = false, more;
    if (!json_open(j, '{')) {
        return false;
    }
    for (size_t i = 0; json_more(j, '}', i, &more) && more; i++) {
        struct path key;
        if (!json_key(j, &key)) {
            return false;
        }
        bool ok;
        if (json_key_is(&key, "withheld")) {
            ok = first_time(j, &key, &seen_withheld) && json_uint(j, &r->withheld);
        } else if (json_key_is(&key, "groups")) {
            ok = first_time(j, &key, &seen_groups) && read_groups(j, l, false);
        } else {
            ok = json_skip(j);
        }
        if (!ok) {
            return false;
        }
    }
    if (j->error != NULL || !json_end(j)) {
        return false;
    }
    if (!seen_withheld) {
        return json_fail(j, 0, "no \"withheld\" member");
    }
    if (!seen_groups) {
        return json_fail(j, 0, "no \"groups\" member");
    }
    return true;
}

/*
 * Reads everything from FD into *BUF, followed by a NUL that the reader does
 * not count, and sets *LEN; or returns false with errno set.
 */
static bool read_all(int fd, char **buf, size_t *len) {
    size_t cap = 65536, n = 0;
    char *b = alloc_array(cap, 1);
    for (;;) {
        if (cap - n < 2) {
            cap *= 2;
            b = grow_array(b, cap, 1);
        }
        ssize_t got = read(fd, b + n, cap - n - 1);
        if (got < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (got == 0) {
            break;
        }
        n += (size_t)got;
    }
    b[n] = '\0';
    *buf = b;
    *len = n;
    return true;
}

/* The index of the shared group a file was offered by, for the merge. */
struct offered {
    size_t *slots; /* shared group indexes, or NONE */
    size_t mask;
    const struct list *shared;
};

static const size_t NONE = (size_t)-1;

static size_t hash_path(const struct path *p) {
    /* FNV-1a, 64-bit. */
    uint64_t h = 14695981039346656037u;
    for (size_t i = 0; i < p->len; i++) {
        h = (h ^ (unsigned char)p->bytes[i]) * 1099511628211u;
    }
    return (size_t)h;
}

static bool same_path(const struct path *a, const struct path *b) {
    return a->len == b->len && memcmp(a->bytes, b->bytes, a->len) == 0;
}

/* The slot P is in, or the empty one it would go in. */
static size_t *slot_of(const struct offered *o, const struct path *p) {
    size_t i = hash_path(p) & o->mask;
    while (o->slots[i] != NONE) {
        const struct group *g = &o->shared->groups[o->slots[i]];
        if (same_path(&o->shared->files[g->first], p)) {
            break;
        }
        i = (i + 1) & o->mask;
    }
    return &o->slots[i];
}

/* Indexes the shared groups of two or more files by the file each offered. */
static bool index_offered(struct offered *o, const struct list *shared, struct json *j) {
    size_t size = 1;
    while (size < shared->group_count * 2) {
        size *= 2;
    }
    o->slots = alloc_array(size, sizeof *o->slots);
    o->mask = size - 1;
    o->shared = shared;
    for (size_t i = 0; i < size; i++) {
        o->slots[i] = NONE;
    }
    for (size_t k = 0; k < shared->group_count; k++) {
        const struct group *g = &shared->groups[k];
        if (g->count < 2) {
            continue;
        }
        const struct path *p = &shared->files[g->first];
        size_t *slot = slot_of(o, p);
        if (*slot != NONE) {
            return json_fail(j, offset_of(j, p), "a file is offered by two groups");
        }
        *slot = k;
    }
    return true;
}

static void merge(struct report *r, const struct list *fc, const struct list *shared,
                  const struct offered *o) {
    size_t n = 0, groups = 0;
    r->files = alloc_array(fc->file_count + shared->file_count, sizeof *r->files);
    r->groups = alloc_array(fc->group_count + shared->group_count, sizeof *r->groups);
    bool *used = alloc_array(shared->group_count, sizeof *used);
    memset(used, 0, shared->group_count * sizeof *used);

    for (size_t gi = 0; gi < fc->group_count; gi++) {
        const struct group *g = &fc->groups[gi];
        if (g->count < 2) {
            continue;
        }
        struct group out = {.first = n, .file_len = g->file_len};
        memcpy(r->files + n, fc->files + g->first, g->count * sizeof *r->files);
        n += g->count;
        for (size_t f = g->first; o != NULL && f < g->first + g->count; f++) {
            size_t k = *slot_of(o, &fc->files[f]);
            if (k == NONE || used[k]) {
                continue;
            }
            const struct group *s = &shared->groups[k];
            used[k] = true;
            memcpy(r->files + n, shared->files + s->first + 1, (s->count - 1) * sizeof *r->files);
            n += s->count - 1;
        }
        out.count = n - out.first;
        r->groups[groups++] = out;
    }
    for (size_t k = 0; k < shared->group_count; k++) {
        const struct group *s = &shared->groups[k];
        if (s->count < 2 || used[k]) {
            continue;
        }
        memcpy(r->files + n, shared->files + s->first, s->count * sizeof *r->files);
        r->groups[groups++] =
            (struct group){.first = n, .count = s->count, .file_len = s->file_len};
        n += s->count;
    }
    r->group_count = groups;
    free(used);
}

static void say_shared_failed(const char *shared) {
    fputs("error: could not read prefilter report ", stderr);
    print_path(stderr, shared, strlen(shared));
    fputs(": ", stderr);
}

bool read_report(struct report *r, const char *shared) {
    *r = (struct report){0};
    char *text;
    size_t len;
    if (!read_all(STDIN_FILENO, &text, &len)) {
        struct failure f = failure_of(errno);
        fputs("error: could not read fclones JSON report: ", stderr);
        print_failure(stderr, &f);
        putc('\n', stderr);
        return false;
    }
    struct json j;
    struct list fc = {0};
    json_init(&j, text, len);
    if (!read_fclones(&j, r, &fc)) {
        fprintf(stderr, "error: could not parse fclones JSON report: %s at byte %zu\n", j.error,
                j.error_at);
        return false;
    }

    struct list sh = {0};
    struct offered o;
    if (shared != NULL) {
        int fd = open(shared, O_RDONLY | O_CLOEXEC);
        if (fd < 0 || !read_all(fd, &text, &len)) {
            /* A read error is named like an open error: Python's open() names a directory. */
            struct failure f = failure_named(errno, shared, strlen(shared));
            say_shared_failed(shared);
            print_failure(stderr, &f);
            putc('\n', stderr);
            return false;
        }
        close(fd);
        json_init(&j, text, len);
        if (!read_shared(&j, r, &sh) || !index_offered(&o, &sh, &j)) {
            say_shared_failed(shared);
            fprintf(stderr, "%s at byte %zu\n", j.error, j.error_at);
            return false;
        }
    }
    merge(r, &fc, &sh, shared != NULL ? &o : NULL);
    return true;
}
