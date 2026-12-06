#!/bin/bash
# Re-creates Vendor/tree-sitter-grammars from pinned upstream sources (PLAN 3.7). Run by hand when a grammar is
# updated; the result is committed. Needs network access and Xcode's clang.
#
# For each grammar: generated src/parser.c, the external scanner and its headers, the LICENSE and the upstream
# highlight queries. Grammars whose parse tables are large get them moved into an LZFSE blob that is restored on
# first use (tools/extract_tables.c, Vendor/tree-sitter-grammars/README.md). Everything else is upstream as is.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
OUT="$ROOT/Vendor/tree-sitter-grammars"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# Parse tables above this many bytes are moved out of the binary.
TABLE_LIMIT=262144

# id | GitHub repo | tag | commit | grammar dir in the repo | highlight queries (comma separated, repo paths)
GRAMMARS='
markdown|tree-sitter-grammars/tree-sitter-markdown|v0.5.4|41ff24a6c775492c543b09228aeb98d1cd2b3a0f|tree-sitter-markdown|tree-sitter-markdown/queries/highlights.scm
markdown_inline|tree-sitter-grammars/tree-sitter-markdown|v0.5.4|41ff24a6c775492c543b09228aeb98d1cd2b3a0f|tree-sitter-markdown-inline|tree-sitter-markdown-inline/queries/highlights.scm
json|tree-sitter/tree-sitter-json|v0.24.8|ee35a6ebefcef0c5c416c0d1ccec7370cfca5a24|.|queries/highlights.scm
yaml|tree-sitter-grammars/tree-sitter-yaml|v0.7.2|7708026449bed86239b1cd5bce6e3c34dbca6415|.|queries/highlights.scm
toml|tree-sitter-grammars/tree-sitter-toml|v0.7.0|64b56832c2cffe41758f28e05c756a3a98d16f41|.|queries/highlights.scm
html|tree-sitter/tree-sitter-html|v0.23.2|5a5ca8551a179998360b4a4ca2c0f366a35acc03|.|queries/highlights.scm
xml|tree-sitter-grammars/tree-sitter-xml|v0.7.0|4b64dd3a03ec002258d6268d712fd93716d6ab57|xml|queries/xml/highlights.scm
css|tree-sitter/tree-sitter-css|v0.25.0|dda5cfc5722c429eaba1c910ca32c2c0c5bb1a3f|.|queries/highlights.scm
javascript|tree-sitter/tree-sitter-javascript|v0.25.0|44c892e0be055ac465d5eeddae6d3e194424e7de|.|queries/highlights.scm,queries/highlights-jsx.scm,queries/highlights-params.scm
typescript|tree-sitter/tree-sitter-typescript|v0.23.2|f975a621f4e7f532fe322e13c4f79495e0a7b2e7|typescript|queries/highlights.scm
tsx|tree-sitter/tree-sitter-typescript|v0.23.2|f975a621f4e7f532fe322e13c4f79495e0a7b2e7|tsx|
python|tree-sitter/tree-sitter-python|v0.25.0|293fdc02038ee2bf0e2e206711b69c90ac0d413f|.|queries/highlights.scm
rust|tree-sitter/tree-sitter-rust|v0.24.2|77a3747266f4d621d0757825e6b11edcbf991ca5|.|queries/highlights.scm
swift|alex-pinkus/tree-sitter-swift|0.7.4-with-generated-files|82bb3a533e0801fd2bbaa11dc49676e10bf41948|.|queries/highlights.scm
go|tree-sitter/tree-sitter-go|v0.25.0|1547678a9da59885853f5f5cc8a99cc203fa2e2c|.|queries/highlights.scm
c|tree-sitter/tree-sitter-c|v0.24.2|b780e47fc780ddc8da13afa35a3f4ed5c157823d|.|queries/highlights.scm
cpp|tree-sitter/tree-sitter-cpp|v0.23.4|f41e1a044c8a84ea9fa8577fdd2eab92ec96de02|.|queries/highlights.scm
c_sharp|tree-sitter/tree-sitter-c-sharp|v0.24.0|d4bbe18103c3380c6454085e589d2610938da142|.|queries/highlights.scm
java|tree-sitter/tree-sitter-java|v0.23.5|94703d5a6bed02b98e438d7cad1136c01a60ba2c|.|queries/highlights.scm
kotlin|fwcd/tree-sitter-kotlin|0.3.8|e1a2d5ad1f61f5740677183cd4125bb071cd2f30|.|queries/highlights.scm
php|tree-sitter/tree-sitter-php|v0.25.2|c1e13490bd656b8869cd47e6f74997ed46750a08|php|queries/highlights.scm
ruby|tree-sitter/tree-sitter-ruby|v0.23.1|71bd32fb7607035768799732addba884a37a6210|.|queries/highlights.scm
bash|tree-sitter/tree-sitter-bash|v0.25.1|a06c2e4415e9bc0346c6b86d401879ffb44058f7|.|queries/highlights.scm
sql|DerekStride/tree-sitter-sql|v0.3.13|release:4c1c0317d44eaea101f37e15f32f4ce49fe06185642558fba4cec56b7c4c6f7a|.|queries/highlights.scm
'

# Only the vendored parts; src/ce_tables.*, src/queries.c, include/, Package.swift and README.md are ours.
rm -rf "$OUT/queries" "$OUT/tables" "$OUT/licenses"
mkdir -p "$OUT/src" "$OUT/queries" "$OUT/tables" "$OUT/licenses"

fetch() {  # repo tag commit → prints checkout dir
  local repo=$1 tag=$2 commit=$3 dir="$WORK/$(echo "$1" | tr / _)"
  if [[ ! -d "$dir" ]]; then
    if [[ $commit == release:* ]]; then
      # tree-sitter-sql commits no generated parser; its release tarball has it.
      mkdir -p "$dir"
      curl -sSfL -o "$dir.tgz" "https://github.com/$repo/releases/download/$tag/$(basename "$repo")-$tag.tar.gz"
      [[ "$(shasum -a 256 "$dir.tgz" | cut -d' ' -f1)" == "${commit#release:}" ]] || { echo "checksum mismatch: $repo" >&2; exit 1; }
      tar -xzf "$dir.tgz" -C "$dir"
    else
      # (Annotated tags make git warn "is not a commit" for shallow clones; harmless.)
      git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" "https://github.com/$repo" "$dir" 2>/dev/null
      [[ "$(git -C "$dir" rev-parse HEAD)" == "$commit" ]] || { echo "commit mismatch: $repo $tag" >&2; exit 1; }
    fi
  fi
  echo "$dir"
}

echo "$GRAMMARS" | while IFS='|' read -r id repo tag commit sub queries; do
  [[ -z "$id" ]] && continue
  echo "== $id ($repo $tag)"
  co=$(fetch "$repo" "$tag" "$commit")
  src="$co/$sub/src"
  dst="$OUT/src/$id"
  rm -rf "$dst"
  mkdir -p "$dst"
  cp -R "$src/tree_sitter" "$dst/"
  cp "$src/parser.c" "$dst/"
  for f in "$src"/scanner.c "$src"/*.h; do [[ -f "$f" ]] && cp "$f" "$dst/"; done
  # YAML's scanner #includes its schema scanner (a .c file; excluded from compilation in Package.swift).
  [[ -f "$src/schema.core.c" ]] && cp "$src/schema.core.c" "$dst/"
  # Shared scanner headers live in ../../common upstream; keep one copy per grammar next to its scanner.
  if [[ -f "$dst/scanner.c" ]] && grep -q '"../../common/scanner.h"' "$dst/scanner.c"; then
    cp "$co/common/scanner.h" "$dst/common_scanner.h"
    sed -i '' 's#"../../common/scanner.h"#"common_scanner.h"#' "$dst/scanner.c"
  fi
  cp "$co/LICENSE" "$OUT/licenses/$id.txt"
  if [[ -n "$queries" ]]; then
    IFS=',' read -ra qs <<< "$queries"
    for i in "${!qs[@]}"; do
      suffix=$([[ $i -eq 0 ]] && echo "" || echo "-$(basename "${qs[$i]}" .scm | sed 's/^highlights-//')")
      cp "$co/${qs[$i]}" "$OUT/queries/$id$suffix.scm"
    done
  fi

  # Large parse tables → compressed blob, restored by ce_load_tables on first use.
  xcrun clang -O1 -w -I"$src" -DPARSER_C="\"$dst/parser.c\"" "$ROOT/scripts/tools/extract_tables.c" -lcompression \
    -Wl,-dead_strip -o "$WORK/extract"
  read -r dense small < <("$WORK/extract" "$WORK/tables.lzfse")
  if (( dense + small > TABLE_LIMIT )); then
    mv "$WORK/tables.lzfse" "$OUT/tables/$id.lzfse"
    awk -v id="$id" -v dense="$dense" -v small="$small" '
      /^#include "tree_sitter\/parser.h"/ { print; print "#include \"../ce_tables.h\""; next }
      /^static const uint16_t ts_parse_table\[/ { skip = 1; next }
      /^static const uint16_t ts_small_parse_table\[\] = \{/ { skip = 1; next }
      skip && /^};/ { skip = 0; next }
      skip { next }
      /static const TSLanguage language = \{/ { sub(/static const TSLanguage/, "static TSLanguage"); print; next }
      /\.parse_table = &ts_parse_table\[0\]\[0\],/ { sub(/&ts_parse_table\[0\]\[0\]/, "NULL"); print; next }
      /\.small_parse_table = ts_small_parse_table,/ { sub(/ts_small_parse_table,/, "NULL,"); print; next }
      /^  return &language;/ {
        print "  static const unsigned char packed[] = {"
        print "#embed \"../../tables/" id ".lzfse\""
        print "  };"
        print "  ce_load_tables(\"" id "\", packed, sizeof packed, " dense ", " small ","
        print "                 &language.parse_table, &language.small_parse_table);"
        print; next
      }
      { print }' "$dst/parser.c" > "$dst/parser.c.new"
    mv "$dst/parser.c.new" "$dst/parser.c"
    grep -q 'ce_load_tables' "$dst/parser.c" && ! grep -q 'ts_parse_table\[' "$dst/parser.c" \
      || { echo "table transform failed: $id" >&2; exit 1; }
    echo "   tables moved out: $dense + $small bytes → $(stat -f %z "$OUT/tables/$id.lzfse") compressed"
  fi
done
# include/ce_grammars.h and src/queries.c follow the grammar and query lists.
IDS=$(echo "$GRAMMARS" | cut -d'|' -f1 | xargs)
python3 - "$OUT" $IDS <<'PY'
import glob, os, sys
out, ids = sys.argv[1], sys.argv[2:]
os.chdir(out)
h = ['// The vendored tree-sitter grammars (Vendor/tree-sitter-grammars/README.md) and their upstream highlight queries.',
     '// Generated by scripts/vendor-grammars.sh.', '#ifndef CE_GRAMMARS_H', '#define CE_GRAMMARS_H', '',
     'typedef struct TSLanguage TSLanguage;', '']
h += [f'const TSLanguage *tree_sitter_{i}(void);' for i in ids]
h += ['', '/// Upstream highlights.scm files (NUL-terminated) by file name without extension (queries/<name>.scm); NULL if',
      '/// there is no such file.', 'const char *ce_highlight_query(const char *name);', '',
      "/// Directory for decompressed parse tables (the app container's Caches). Unset, tables are decompressed into",
      '/// memory. Set before the first grammar is used.', 'void ce_grammar_set_cache_directory(const char *path);', '',
      '#endif', '']
open('include/ce_grammars.h', 'w').write('\n'.join(h))
names = sorted(os.path.basename(f)[:-4] for f in glob.glob('queries/*.scm'))
q = ['// Upstream highlight queries, embedded from queries/*.scm. Generated by scripts/vendor-grammars.sh.',
     '#include "../include/ce_grammars.h"', '#include <string.h>', '', '#pragma clang diagnostic ignored "-Wc23-extensions"', '']
for n in names:
    q += [f'static const char q_{n.replace("-", "_")}[] = {{', f'#embed "../queries/{n}.scm"', '  , 0};']
q += ['', 'const char *ce_highlight_query(const char *name) {']
q += [f'  if (strcmp(name, "{n}") == 0) return q_{n.replace("-", "_")};' for n in names]
q += ['  return NULL;', '}', '']
open('src/queries.c', 'w').write('\n'.join(q))
PY
echo "Vendored into $OUT"
