#ifndef CE_TSZONE_H
#define CE_TSZONE_H

/// Malloc zones for syntax trees (PLAN 3.12).
///
/// Syntax trees are dropped and rebuilt (inactive tabs, memory pressure). Freed into the default zone, their pages
/// sit between long-lived app objects and in malloc's per-CPU magazines, stay dirty, and keep the footprint at its
/// high-water mark: `malloc_zone_pressure_relief` does not return them. So the trees that share nodes (one
/// document's tree and its edited and reparsed successors) get a zone of their own, destroyed with the last of them,
/// which hands every page back at once.
///
/// tree-sitter allocates in the zone entered on the calling thread, and in the default zone otherwise (grammars,
/// queries, query cursors). Frees and reallocs go to the zone that owns the pointer.

/// Installs tree-sitter's allocator. Call before any other tree-sitter function; later calls do nothing.
void ce_tszone_install(void);

/// A new zone (named "tree-sitter").
void *ce_tszone_create(void);

/// Destroys a zone and returns all its memory. Nothing allocated in it may be used afterwards.
void ce_tszone_destroy(void *zone);

/// Makes `zone` (or the default zone, for NULL) the one tree-sitter allocates in on this thread; returns the previous
/// one, for `ce_tszone_leave`.
void *ce_tszone_enter(void *zone);
void ce_tszone_leave(void *previous);

#endif
