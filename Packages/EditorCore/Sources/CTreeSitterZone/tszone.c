#include "tszone.h"
#include <dispatch/dispatch.h>
#include <malloc/malloc.h>
#include <stdlib.h>
#include <tree_sitter/api.h>

static _Thread_local malloc_zone_t *current;

static int owns(malloc_zone_t *z, void *p) { return z->size(z, p) != 0; }

static void *ts_zone_malloc(size_t n) { return current ? malloc_zone_malloc(current, n) : malloc(n); }
static void *ts_zone_calloc(size_t c, size_t n) { return current ? malloc_zone_calloc(current, c, n) : calloc(c, n); }

// realloc() and free() find the owning zone themselves; the checks only take the short way for the current zone.
static void *ts_zone_realloc(void *p, size_t n) {
    if (!p) return ts_zone_malloc(n);
    if (current && owns(current, p)) return malloc_zone_realloc(current, p, n);
    return realloc(p, n);
}

static void ts_zone_free(void *p) {
    if (!p) return;
    if (current && owns(current, p)) malloc_zone_free(current, p);
    else free(p);
}

static void install(void *unused) {
    (void)unused;
    ts_set_allocator(ts_zone_malloc, ts_zone_calloc, ts_zone_realloc, ts_zone_free);
}

void ce_tszone_install(void) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, install);
}

void *ce_tszone_create(void) {
    malloc_zone_t *z = malloc_create_zone(0, 0);
    malloc_set_zone_name(z, "tree-sitter");
    return z;
}

void ce_tszone_destroy(void *zone) { malloc_destroy_zone(zone); }

void *ce_tszone_enter(void *zone) {
    void *previous = current;
    current = zone;
    return previous;
}

void ce_tszone_leave(void *previous) { current = previous; }
