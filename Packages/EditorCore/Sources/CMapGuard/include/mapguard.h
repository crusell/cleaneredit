#ifndef CE_MAPGUARD_H
#define CE_MAPGUARD_H

#include <stddef.h>

/// Truncation safety for memory-mapped files (PLAN 3.2, 9 "mmap without a clone").
///
/// Reading a mapped page that lies beyond the end of a file another process has truncated raises SIGBUS. The
/// guard handles SIGBUS/SIGSEGV for registered ranges only: it maps a zero-filled page over the faulting page
/// (the read is retried and sees zeros) and counts the fault, so the owner can tell its source is damaged.
/// Faults outside registered ranges go to the previously installed handler, or crash as before.

/// Installs the signal handlers once. Returns 0 on success.
int ce_mapguard_install(void);

/// Registers `[base, base + length)`; returns a slot (>= 0), or -1 if all slots are in use.
int ce_mapguard_add(const void *base, size_t length);

/// Unregisters a slot. Call before unmapping the range.
void ce_mapguard_remove(int slot);

/// Number of faults absorbed in `slot` since it was registered.
unsigned long ce_mapguard_faults(int slot);

#endif
