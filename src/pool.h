/*
 * A few threads that run one read-only function on items the main thread
 * puts, ahead of it, while it takes the results back in the order it put the
 * items. See pool.c.
 */
#ifndef POOL_H
#define POOL_H

#include <stdbool.h>
#include <stddef.h>

/*
 * Fills RESULT for ITEM, with SCRATCH, the calling thread's own buffer of the
 * pool's scratch size. It runs on a worker or on the main thread, so it reads
 * only ITEM and writes only RESULT and SCRATCH.
 */
typedef void pool_work(const void *item, void *result, void *scratch);

struct pool;

/*
 * Starts a pool that runs WORK on at most WINDOW items put and not yet
 * released, each result RESULT_SIZE bytes. It runs with as many of its
 * threads as could be started, none included.
 */
struct pool *pool_start(size_t window, size_t result_size, size_t scratch_size, pool_work *work);

/* Whether WINDOW items are put and not released, so none can be put. */
bool pool_full(const struct pool *p);

/* Puts ITEM, which must stay valid until its result is released. */
void pool_put(struct pool *p, const void *item);

/*
 * The result for the oldest item put and not released, waiting for it, or
 * working it out on this thread if no worker has taken it. Good until
 * pool_release.
 */
void *pool_next(struct pool *p);

/* Releases the result pool_next gave, making room for one more item. */
void pool_release(struct pool *p);

/* Stops the workers and frees the pool, once every item put is released. */
void pool_stop(struct pool *p);

#endif
