// Moves the two big parse tables of a tree-sitter parser.c (ts_parse_table and ts_small_parse_table) out of the
// binary: writes them LZFSE-compressed to OUT and prints the byte sizes. scripts/vendor-grammars.sh then removes
// the tables from parser.c and embeds the compressed blob; ce_load_tables (Vendor/tree-sitter-grammars/src/
// ce_tables.c) restores them on first use. Keeps the app bundle within its size budget (PLAN 7); see
// Vendor/tree-sitter-grammars/README.md.
//
//   clang -O1 -DPARSER_C='"<dir>/parser.c"' extract_tables.c -lcompression -Wl,-dead_strip -o extract
//   ./extract OUT        → prints "<dense bytes> <small bytes>"
#include <compression.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include PARSER_C

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  size_t dense = sizeof ts_parse_table, small = sizeof ts_small_parse_table;
  size_t total = dense + small;
  uint8_t *raw = malloc(total), *packed = malloc(total + 4096);
  memcpy(raw, ts_parse_table, dense);
  memcpy(raw + dense, ts_small_parse_table, small);
  size_t n = compression_encode_buffer(packed, total + 4096, raw, total, NULL, COMPRESSION_LZFSE);
  if (n == 0) return 1;
  FILE *f = fopen(argv[1], "wb");
  if (!f || fwrite(packed, 1, n, f) != n || fclose(f) != 0) return 1;
  printf("%zu %zu\n", dense, small);
  return 0;
}
