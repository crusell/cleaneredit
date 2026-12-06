// The vendored tree-sitter grammars (Vendor/tree-sitter-grammars/README.md) and their upstream highlight queries.
#ifndef CE_GRAMMARS_H
#define CE_GRAMMARS_H

typedef struct TSLanguage TSLanguage;

const TSLanguage *tree_sitter_markdown(void);
const TSLanguage *tree_sitter_markdown_inline(void);
const TSLanguage *tree_sitter_json(void);
const TSLanguage *tree_sitter_yaml(void);
const TSLanguage *tree_sitter_toml(void);
const TSLanguage *tree_sitter_html(void);
const TSLanguage *tree_sitter_xml(void);
const TSLanguage *tree_sitter_css(void);
const TSLanguage *tree_sitter_javascript(void);
const TSLanguage *tree_sitter_typescript(void);
const TSLanguage *tree_sitter_tsx(void);
const TSLanguage *tree_sitter_python(void);
const TSLanguage *tree_sitter_rust(void);
const TSLanguage *tree_sitter_swift(void);
const TSLanguage *tree_sitter_go(void);
const TSLanguage *tree_sitter_c(void);
const TSLanguage *tree_sitter_cpp(void);
const TSLanguage *tree_sitter_c_sharp(void);
const TSLanguage *tree_sitter_java(void);
const TSLanguage *tree_sitter_kotlin(void);
const TSLanguage *tree_sitter_php(void);
const TSLanguage *tree_sitter_ruby(void);
const TSLanguage *tree_sitter_bash(void);
const TSLanguage *tree_sitter_sql(void);

/// Upstream highlights.scm files (NUL-terminated) by file name without extension (queries/<name>.scm); NULL if
/// there is no such file.
const char *ce_highlight_query(const char *name);

/// Directory for decompressed parse tables (the app container's Caches). Unset, tables are decompressed into
/// memory. Set before the first grammar is used.
void ce_grammar_set_cache_directory(const char *path);

#endif
