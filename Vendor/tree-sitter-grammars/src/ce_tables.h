// Parse tables moved out of a grammar's binary (scripts/vendor-grammars.sh, README.md).
#ifndef CE_TABLES_H
#define CE_TABLES_H
#include <stddef.h>
#include <stdint.h>

/// Restores `dense` and `small` from `packed` (LZFSE) once; later calls return at once. Thread-safe.
void ce_load_tables(const char *name, const unsigned char *packed, size_t packedLength, size_t denseBytes,
                    size_t smallBytes, const uint16_t **dense, const uint16_t **small);
#endif
