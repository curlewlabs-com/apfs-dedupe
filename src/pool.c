/*
 * The pool: a few threads that run one read-only function ahead of the main
 * thread, which takes the results back in put order and does all else
 * itself, so it decides as one thread would on input that does not change.
 *
 * Items go round a ring of window slots, in put order. A worker takes the
 * oldest item no thread has taken, works it out unlocked and marks its slot
 * done. The main thread waits for the oldest slot; if no worker has taken
 * its item, it works the item out itself. So a pool whose threads could not
 * be started, none of them, runs every item on the main thread, in order,
 * when it needs it: the run one thread makes, call for call.
 *
 * An allocation that fails on a worker ends the run there, as on the main
 * thread (memory.c). That is the same state as the process killed at that
 * moment: a swap left pending keeps the displaced file in the work
 * directory, which the next apply reports (docs/architecture.md,
 * "Windowless and crash-safe").
 */
#include "pool.h"

#include <pthread.h>
#include <stdlib.h>

#include "memory.h"

/*
 * Fixed, so a run does the same on every Mac and in a virtual machine. The
 * work waits on the kernel for file metadata rather than on a processor, so
 * four threads keep four reads in flight however few cores a Mac has. On the
 * largest tree measured, a dry run took 44 minutes on four threads against
 * 162 on one; other counts were not measured. Four are few enough that the
 * threads' buffers stay small.
 */
enum { POOL_THREADS = 4 };

struct pool {
    pthread_mutex_t lock;
    pthread_cond_t put_cond;  /* an item was put, or the pool is stopping */
    pthread_cond_t done_cond; /* a slot is done */
    pool_work *work;
    size_t window, result_size;
    const void **items;
    unsigned char *results;
    bool *done;
    /* Counts of items since the start: put, taken by a thread, released. */
    size_t put, taken, released;
    bool stopping;
    unsigned char *scratch; /* one buffer for each thread, the main thread's last */
    size_t scratch_size;
    pthread_t threads[POOL_THREADS];
    size_t thread_count;
};

static void *result_at(struct pool *p, size_t n) {
    return p->results + (n % p->window) * p->result_size;
}

/* Works out item N on the calling thread, whose scratch is SCRATCH; called with the lock held. */
static void work_out(struct pool *p, size_t n, unsigned char *scratch) {
    pthread_mutex_unlock(&p->lock);
    p->work(p->items[n % p->window], result_at(p, n), scratch);
    pthread_mutex_lock(&p->lock);
    p->done[n % p->window] = true;
    pthread_cond_broadcast(&p->done_cond);
}

struct worker {
    struct pool *pool;
    unsigned char *scratch;
};

static void *worker_main(void *arg) {
    struct worker *w = arg;
    struct pool *p = w->pool;
    pthread_mutex_lock(&p->lock);
    for (;;) {
        while (!p->stopping && p->taken == p->put) {
            pthread_cond_wait(&p->put_cond, &p->lock);
        }
        if (p->stopping) {
            break;
        }
        work_out(p, p->taken++, w->scratch);
    }
    pthread_mutex_unlock(&p->lock);
    free(w);
    return NULL;
}

struct pool *pool_start(size_t window, size_t result_size, size_t scratch_size, pool_work *work) {
    struct pool *p = alloc_array(1, sizeof *p);
    *p = (struct pool){
        .work = work,
        .window = window,
        .result_size = result_size,
        .items = alloc_array(window, sizeof *p->items),
        .results = alloc_array(window, result_size),
        .done = alloc_array(window, sizeof *p->done),
        .scratch = alloc_array(POOL_THREADS + 1, scratch_size),
        .scratch_size = scratch_size,
    };
    for (size_t i = 0; i < window; i++) {
        p->done[i] = false;
    }
    pthread_mutex_init(&p->lock, NULL);
    pthread_cond_init(&p->put_cond, NULL);
    pthread_cond_init(&p->done_cond, NULL);
    for (size_t i = 0; i < POOL_THREADS; i++) {
        struct worker *w = alloc_array(1, sizeof *w);
        *w = (struct worker){p, p->scratch + i * scratch_size};
        if (pthread_create(&p->threads[p->thread_count], NULL, worker_main, w) != 0) {
            free(w);
            break;
        }
        p->thread_count++;
    }
    return p;
}

bool pool_full(const struct pool *p) { return p->put - p->released == p->window; }

void pool_put(struct pool *p, const void *item) {
    pthread_mutex_lock(&p->lock);
    p->items[p->put % p->window] = item;
    p->put++;
    pthread_cond_signal(&p->put_cond);
    pthread_mutex_unlock(&p->lock);
}

void *pool_next(struct pool *p) {
    size_t n = p->released;
    pthread_mutex_lock(&p->lock);
    while (!p->done[n % p->window]) {
        if (p->taken == n) {
            work_out(p, p->taken++, p->scratch + POOL_THREADS * p->scratch_size);
        } else {
            pthread_cond_wait(&p->done_cond, &p->lock);
        }
    }
    pthread_mutex_unlock(&p->lock);
    return result_at(p, n);
}

void pool_release(struct pool *p) {
    pthread_mutex_lock(&p->lock);
    p->done[p->released % p->window] = false;
    p->released++;
    pthread_mutex_unlock(&p->lock);
}

void pool_stop(struct pool *p) {
    pthread_mutex_lock(&p->lock);
    p->stopping = true;
    pthread_cond_broadcast(&p->put_cond);
    pthread_mutex_unlock(&p->lock);
    for (size_t i = 0; i < p->thread_count; i++) {
        pthread_join(p->threads[i], NULL);
    }
    pthread_cond_destroy(&p->done_cond);
    pthread_cond_destroy(&p->put_cond);
    pthread_mutex_destroy(&p->lock);
    free(p->scratch);
    free(p->done);
    free(p->results);
    free(p->items);
    free(p);
}
