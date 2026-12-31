/*
 * The prefilter's walk: which of the scopes' files fclones is given, and
 * which are withheld as proven clones of a file it is given.
 *
 * Two passes. The first lists every directory under the scopes and records
 * the clone candidates: regular files with a clone id, a clone count of at
 * least 2, one link, no compression or dataless flag, at least --min bytes,
 * and a path no --exclude might drop. Candidates with the same device, clone
 * id and size read the same extents, so their bytes are equal; each such set
 * of two or more is given to fclones as its first file, and the rest are
 * withheld.
 *
 * The second pass offers fclones as few paths as it can: a directory whose
 * subtree holds no withheld file goes as the directory, which fclones walks
 * itself (its own walk is parallel and does one stat per entry, while each
 * path read from stdin costs it two, serially); only the directories on the
 * way to a withheld file are split into their files and subdirectories.
 *
 * A directory that cannot be listed, holds a name a line of stdin cannot
 * carry, or holds an entry the listing could not classify, is not recorded:
 * nothing under it is withheld, so it is offered whole and fclones lists it,
 * and reports why it cannot. A directory on another device or a mount point
 * is left out, as fclones --one-fs leaves it, as are symlinks and special
 * files, which fclones skips without -L and -S.
 *
 * The listing is one call from a directory to its entries or an errno
 * (list_dir), made on the pool's threads ahead of the walk (pool.c), with
 * all the bookkeeping here, on the main thread. The walk takes the listings
 * in the order it queued the directories, so it records the candidates in
 * the same order whatever order the listings finish in, and that order
 * decides the order of the sets and of the files within one.
 */
#include "walk.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "bulk.h"
#include "memory.h"
#include "pool.h"
#include "utf8.h"

/*
 * How many directories the listing may run ahead of the walk: enough to keep
 * the pool's threads busy, while each listing waits in memory, whole, until
 * the walk takes it.
 */
enum { LIST_AHEAD = 64 };

struct dir {
    struct dir *parent; /* NULL for a scope */
    char *path;
    size_t len;
    bool split; /* on the way to a withheld file */
    /* The names to offer one by one if the directory is split, then its
     * subdirectories' names, each NUL-terminated. */
    char *names;
    size_t offer_count, subdir_count;
    struct dir **children; /* for each subdirectory, its node, or NULL if it is not listed */
};

struct candidate {
    int32_t dev;
    uint64_t clone_id;
    int64_t size;
    size_t seq; /* the order in which the walk recorded it */
    struct dir *parent;
    char *path;
    size_t len;
    bool withheld;
};

struct walk {
    int32_t scope_dev;
    uint64_t min_size;
    const struct excludes *x;
    struct dir **queue;
    size_t queue_head, queue_len, queue_capacity;
    struct candidate *candidates;
    size_t candidate_count, candidate_capacity;
    char *path; /* the entry being looked at */
    size_t path_capacity;
};

bool describable(const char *name, size_t len) {
    for (size_t i = 0; i < len;) {
        uint32_t code;
        size_t n = utf8_sequence((const unsigned char *)name + i, len - i, &code);
        if (n == 0 || code == '\n' || code == '\r') {
            return false;
        }
        i += n;
    }
    return true;
}

static char *copy_bytes(const char *s, size_t len) {
    char *p = alloc_array(len + 1, 1);
    memcpy(p, s, len);
    p[len] = '\0';
    return p;
}

static struct dir *new_dir(struct walk *w, struct dir *parent, const char *path, size_t len) {
    struct dir *d = alloc_array(1, sizeof *d);
    *d = (struct dir){.parent = parent, .path = copy_bytes(path, len), .len = len};
    if (w->queue_len == w->queue_capacity) {
        w->queue_capacity = w->queue_capacity == 0 ? 1024 : w->queue_capacity * 2;
        w->queue = grow_array(w->queue, w->queue_capacity, sizeof *w->queue);
    }
    w->queue[w->queue_len++] = d;
    return d;
}

/* The prefix of a path in D: its path, with a '/' after it unless it ends in one. */
static size_t prefix_len(const struct dir *d) {
    return d->len > 0 && d->path[d->len - 1] == '/' ? d->len : d->len + 1;
}

/* Sets w->path to D's prefix and NAME, and returns its length. */
static size_t entry_path(struct walk *w, const struct dir *d, const char *name, size_t name_len) {
    size_t prefix = prefix_len(d);
    size_t len = prefix + name_len;
    if (w->path_capacity < len + 1) {
        w->path_capacity = (len + 1) * 2;
        w->path = grow_array(w->path, w->path_capacity, 1);
    }
    memcpy(w->path, d->path, d->len);
    w->path[prefix - 1] = '/';
    memcpy(w->path + prefix, name, name_len);
    w->path[len] = '\0';
    return len;
}

static bool candidate(const struct walk *w, const struct entry *e, const char *path, size_t len) {
    return e->has_clone_id && e->clone_id != 0 && e->has_clone_refcnt && e->clone_refcnt >= 2 &&
           e->nlink == 1 && e->size >= 0 && (uint64_t)e->size >= w->min_size &&
           (e->flags & (UF_COMPRESSED | SF_DATALESS)) == 0 && !might_exclude(w->x, path, len);
}

/* What visit does with each entry of a directory. */
enum kind {
    /* Not offered here: a candidate (offered later if it is not withheld),
     * a symlink or special file, or a directory fclones would not walk. */
    LEFT_OUT,
    BY_NAME, /* offered by its own path if the directory is split */
    SUBDIR,  /* a subdirectory, offered whole or split in its turn */
};

/* What one listed directory adds to the walk. */
static void visit(struct walk *w, struct dir *d, const struct listing *l) {
    for (size_t i = 0; i < l->count; i++) {
        const struct entry *e = &l->entries[i];
        if (e->objtype == ENTRY_UNKNOWN || !describable(entry_name(l, e), e->name_len)) {
            return;
        }
    }
    enum kind *kind = alloc_array(l->count, sizeof *kind);
    struct dir **listed = alloc_array(l->count, sizeof *listed);
    size_t names_size = 0;
    for (size_t i = 0; i < l->count; i++) {
        const struct entry *e = &l->entries[i];
        const char *name = entry_name(l, e);
        size_t len = entry_path(w, d, name, e->name_len);
        kind[i] = LEFT_OUT;
        listed[i] = NULL;
        if (e->objtype == ENTRY_DIR) {
            if (e->mounted_on || e->dev != w->scope_dev || prune_matches(w->x, w->path, len)) {
                continue;
            }
            kind[i] = SUBDIR;
            d->subdir_count++;
            /* A dataless directory is not listed here: it is fclones' to list or not. */
            if ((e->flags & SF_DATALESS) == 0) {
                listed[i] = new_dir(w, d, w->path, len);
            }
        } else if (e->objtype == ENTRY_FILE && !candidate(w, e, w->path, len)) {
            kind[i] = BY_NAME;
        } else if (e->objtype == ENTRY_FILE) {
            if (w->candidate_count == w->candidate_capacity) {
                w->candidate_capacity =
                    w->candidate_capacity == 0 ? 256 : w->candidate_capacity * 2;
                w->candidates =
                    grow_array(w->candidates, w->candidate_capacity, sizeof *w->candidates);
            }
            w->candidates[w->candidate_count] = (struct candidate){
                .dev = e->dev,
                .clone_id = e->clone_id,
                .size = e->size,
                .seq = w->candidate_count,
                .parent = d,
                .path = copy_bytes(w->path, len),
                .len = len,
            };
            w->candidate_count++;
        }
        if (kind[i] != LEFT_OUT) {
            names_size += e->name_len + 1;
        }
    }
    /* The names offered by name first, then the subdirectories', each in listing order. */
    d->names = alloc_array(names_size, 1);
    d->children = alloc_array(d->subdir_count, sizeof *d->children);
    size_t at = 0, child = 0;
    for (size_t pass = 0; pass < 2; pass++) {
        enum kind want = pass == 0 ? BY_NAME : SUBDIR;
        for (size_t i = 0; i < l->count; i++) {
            if (kind[i] != want) {
                continue;
            }
            const struct entry *e = &l->entries[i];
            memcpy(d->names + at, entry_name(l, e), e->name_len + 1);
            at += e->name_len + 1;
            if (want == BY_NAME) {
                d->offer_count++;
            } else {
                d->children[child++] = listed[i];
            }
        }
    }
    free(kind);
    free(listed);
}

/*
 * The order fclones lists a group's files in: its Path orders by parent
 * before name, so a shallower path sorts first and paths of one depth compare
 * component by component.
 */
static int fclones_order(const char *a, size_t alen, const char *b, size_t blen) {
    size_t adepth = 0, bdepth = 0;
    for (size_t i = 0; i < alen; i++) {
        adepth += a[i] == '/';
    }
    for (size_t i = 0; i < blen; i++) {
        bdepth += b[i] == '/';
    }
    if (adepth != bdepth) {
        return adepth < bdepth ? -1 : 1;
    }
    size_t apos = 0, bpos = 0;
    while (apos <= alen && bpos <= blen) {
        const char *as = memchr(a + apos, '/', alen - apos);
        const char *bs = memchr(b + bpos, '/', blen - bpos);
        size_t aend = as != NULL ? (size_t)(as - a) : alen;
        size_t bend = bs != NULL ? (size_t)(bs - b) : blen;
        size_t an = aend - apos, bn = bend - bpos;
        int c = memcmp(a + apos, b + bpos, an < bn ? an : bn);
        if (c != 0) {
            return c;
        }
        if (an != bn) {
            return an < bn ? -1 : 1;
        }
        apos = aend + 1;
        bpos = bend + 1;
    }
    return 0;
}

static int by_stream(const void *pa, const void *pb) {
    const struct candidate *a = *(struct candidate *const *)pa;
    const struct candidate *b = *(struct candidate *const *)pb;
    if (a->dev != b->dev) {
        return a->dev < b->dev ? -1 : 1;
    }
    if (a->clone_id != b->clone_id) {
        return a->clone_id < b->clone_id ? -1 : 1;
    }
    if (a->size != b->size) {
        return a->size < b->size ? -1 : 1;
    }
    return a->seq < b->seq ? -1 : a->seq > b->seq;
}

static int by_fclones_order(const void *pa, const void *pb) {
    const struct candidate *a = *(struct candidate *const *)pa;
    const struct candidate *b = *(struct candidate *const *)pb;
    return fclones_order(a->path, a->len, b->path, b->len);
}

static int by_path(const void *pa, const void *pb) {
    const struct candidate *a = *(struct candidate *const *)pa;
    const struct candidate *b = *(struct candidate *const *)pb;
    return strcmp(a->path, b->path);
}

/* A set, while the sets are put in the order their first file was recorded in. */
struct pending_set {
    size_t first_seq;
    struct shared_set set;
};

static int by_first_seq(const void *pa, const void *pb) {
    const struct pending_set *a = pa, *b = pb;
    return a->first_seq < b->first_seq ? -1 : a->first_seq > b->first_seq;
}

/* Groups the candidates into sets of two or more, and marks the withheld ones. */
static void make_sets(struct walk *w, struct walk_result *out) {
    size_t n = w->candidate_count;
    struct candidate **order = alloc_array(n, sizeof *order);
    for (size_t i = 0; i < n; i++) {
        order[i] = &w->candidates[i];
    }
    qsort(order, n, sizeof *order, by_stream);
    struct pending_set *sets = NULL;
    size_t set_count = 0;
    for (size_t start = 0, end; start < n; start = end) {
        end = start + 1;
        while (end < n && order[end]->dev == order[start]->dev &&
               order[end]->clone_id == order[start]->clone_id &&
               order[end]->size == order[start]->size) {
            end++;
        }
        if (end - start < 2) {
            continue;
        }
        size_t first_seq = order[start]->seq;
        qsort(order + start, end - start, sizeof *order, by_fclones_order);
        struct path *files = alloc_array(end - start, sizeof *files);
        for (size_t i = start; i < end; i++) {
            files[i - start] = (struct path){order[i]->path, order[i]->len};
            order[i]->withheld = i > start;
        }
        sets = grow_array(sets, set_count + 1, sizeof *sets);
        sets[set_count++] = (struct pending_set){
            first_seq,
            {.file_len = (uint64_t)order[start]->size, .files = files, .count = end - start}};
        out->withheld += end - start - 1;
    }
    qsort(sets, set_count, sizeof *sets, by_first_seq);
    out->sets = alloc_array(set_count, sizeof *out->sets);
    for (size_t i = 0; i < set_count; i++) {
        out->sets[i] = sets[i].set;
    }
    out->set_count = set_count;
    free(sets);
    free(order);
}

static void offer(struct walk_result *out, size_t *capacity, const char *path, size_t len) {
    if (*capacity - out->offered_len < len + 1) {
        *capacity = (out->offered_len + len + 1) * 2;
        out->offered = grow_array(out->offered, *capacity, 1);
    }
    memcpy(out->offered + out->offered_len, path, len);
    out->offered[out->offered_len + len] = '\n';
    out->offered_len += len + 1;
}

/* The second pass: what fclones is given, given the withheld files. */
static void offer_paths(struct walk *w, struct dir **scopes, size_t scope_count,
                        struct walk_result *out) {
    for (size_t i = 0; i < w->candidate_count; i++) {
        if (!w->candidates[i].withheld) {
            continue;
        }
        for (struct dir *d = w->candidates[i].parent; d != NULL && !d->split; d = d->parent) {
            d->split = true;
        }
    }
    size_t capacity = 0;
    struct dir **stack = alloc_array(scope_count, sizeof *stack);
    size_t depth = 0, stack_capacity = scope_count;
    for (size_t i = 0; i < scope_count; i++) {
        if (scopes[i]->split) {
            stack[depth++] = scopes[i];
        } else {
            /* Nothing withheld: fclones walks the whole scope. */
            offer(out, &capacity, scopes[i]->path, scopes[i]->len);
        }
    }
    while (depth > 0) {
        struct dir *d = stack[--depth];
        const char *name = d->names;
        for (size_t i = 0; i < d->offer_count; i++) {
            size_t len = strlen(name);
            size_t path_len = entry_path(w, d, name, len);
            offer(out, &capacity, w->path, path_len);
            name += len + 1;
        }
        for (size_t i = 0; i < d->subdir_count; i++) {
            size_t len = strlen(name);
            struct dir *child = d->children[i];
            if (child != NULL && child->split) {
                if (depth == stack_capacity) {
                    stack_capacity *= 2;
                    stack = grow_array(stack, stack_capacity, sizeof *stack);
                }
                stack[depth++] = child;
            } else {
                /* It holds nothing withheld: fclones walks it. */
                size_t path_len = entry_path(w, d, name, len);
                offer(out, &capacity, w->path, path_len);
            }
            name += len + 1;
        }
    }
    free(stack);
    /* The set's first files and the candidates with no clone in the scopes,
     * wherever they are not under a directory offered whole. */
    struct candidate **kept = alloc_array(w->candidate_count, sizeof *kept);
    size_t kept_count = 0;
    for (size_t i = 0; i < w->candidate_count; i++) {
        if (!w->candidates[i].withheld && w->candidates[i].parent->split) {
            kept[kept_count++] = &w->candidates[i];
        }
    }
    qsort(kept, kept_count, sizeof *kept, by_path);
    for (size_t i = 0; i < kept_count; i++) {
        offer(out, &capacity, kept[i]->path, kept[i]->len);
    }
    free(kept);
}

/* What the pool gives back for a directory: its entries, or the errno that stopped the listing. */
struct listed {
    int error;
    struct listing listing;
};

static void list_item(const void *item, void *result, void *scratch) {
    const struct dir *d = item;
    struct listed *out = result;
    out->listing = (struct listing){0};
    out->error = list_dir(d->path, scratch, &out->listing);
}

int walk_scopes(char *const *scopes, size_t count, uint64_t min_size, const struct excludes *x,
                struct walk_result *out) {
    *out = (struct walk_result){0};
    struct stat st;
    if (lstat(scopes[0], &st) != 0) {
        out->failed_scope = scopes[0];
        return errno;
    }
    struct walk w = {
        .scope_dev = st.st_dev,
        .min_size = min_size > 0 ? min_size : 1,
        .x = x,
    };
    struct dir **roots = alloc_array(count, sizeof *roots);
    for (size_t i = 0; i < count; i++) {
        roots[i] = new_dir(&w, NULL, scopes[i], strlen(scopes[i]));
    }
    struct pool *pool = pool_start(LIST_AHEAD, sizeof(struct listed), BULK_BUFFER, list_item);
    size_t put = 0;
    while (w.queue_head < w.queue_len) {
        while (put < w.queue_len && !pool_full(pool)) {
            pool_put(pool, w.queue[put++]);
        }
        struct listed *l = pool_next(pool);
        struct dir *d = w.queue[w.queue_head++];
        if (l->error == 0) {
            visit(&w, d, &l->listing);
        }
        free_listing(&l->listing);
        pool_release(pool);
    }
    pool_stop(pool);
    make_sets(&w, out);
    offer_paths(&w, roots, count, out);
    return 0;
}
