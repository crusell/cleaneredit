// Upstream highlight queries, embedded from queries/*.scm.
#include "../include/ce_grammars.h"
#include <string.h>

#pragma clang diagnostic ignored "-Wc23-extensions"

static const char q_bash[] = {
#embed "../queries/bash.scm"
  , 0};
static const char q_c[] = {
#embed "../queries/c.scm"
  , 0};
static const char q_c_sharp[] = {
#embed "../queries/c_sharp.scm"
  , 0};
static const char q_cpp[] = {
#embed "../queries/cpp.scm"
  , 0};
static const char q_css[] = {
#embed "../queries/css.scm"
  , 0};
static const char q_go[] = {
#embed "../queries/go.scm"
  , 0};
static const char q_html[] = {
#embed "../queries/html.scm"
  , 0};
static const char q_java[] = {
#embed "../queries/java.scm"
  , 0};
static const char q_javascript[] = {
#embed "../queries/javascript.scm"
  , 0};
static const char q_javascript_jsx[] = {
#embed "../queries/javascript-jsx.scm"
  , 0};
static const char q_javascript_params[] = {
#embed "../queries/javascript-params.scm"
  , 0};
static const char q_json[] = {
#embed "../queries/json.scm"
  , 0};
static const char q_kotlin[] = {
#embed "../queries/kotlin.scm"
  , 0};
static const char q_markdown[] = {
#embed "../queries/markdown.scm"
  , 0};
static const char q_markdown_inline[] = {
#embed "../queries/markdown_inline.scm"
  , 0};
static const char q_php[] = {
#embed "../queries/php.scm"
  , 0};
static const char q_python[] = {
#embed "../queries/python.scm"
  , 0};
static const char q_ruby[] = {
#embed "../queries/ruby.scm"
  , 0};
static const char q_rust[] = {
#embed "../queries/rust.scm"
  , 0};
static const char q_sql[] = {
#embed "../queries/sql.scm"
  , 0};
static const char q_swift[] = {
#embed "../queries/swift.scm"
  , 0};
static const char q_toml[] = {
#embed "../queries/toml.scm"
  , 0};
static const char q_typescript[] = {
#embed "../queries/typescript.scm"
  , 0};
static const char q_xml[] = {
#embed "../queries/xml.scm"
  , 0};
static const char q_yaml[] = {
#embed "../queries/yaml.scm"
  , 0};

const char *ce_highlight_query(const char *name) {
  if (strcmp(name, "bash") == 0) return q_bash;
  if (strcmp(name, "c") == 0) return q_c;
  if (strcmp(name, "c_sharp") == 0) return q_c_sharp;
  if (strcmp(name, "cpp") == 0) return q_cpp;
  if (strcmp(name, "css") == 0) return q_css;
  if (strcmp(name, "go") == 0) return q_go;
  if (strcmp(name, "html") == 0) return q_html;
  if (strcmp(name, "java") == 0) return q_java;
  if (strcmp(name, "javascript") == 0) return q_javascript;
  if (strcmp(name, "javascript-jsx") == 0) return q_javascript_jsx;
  if (strcmp(name, "javascript-params") == 0) return q_javascript_params;
  if (strcmp(name, "json") == 0) return q_json;
  if (strcmp(name, "kotlin") == 0) return q_kotlin;
  if (strcmp(name, "markdown") == 0) return q_markdown;
  if (strcmp(name, "markdown_inline") == 0) return q_markdown_inline;
  if (strcmp(name, "php") == 0) return q_php;
  if (strcmp(name, "python") == 0) return q_python;
  if (strcmp(name, "ruby") == 0) return q_ruby;
  if (strcmp(name, "rust") == 0) return q_rust;
  if (strcmp(name, "sql") == 0) return q_sql;
  if (strcmp(name, "swift") == 0) return q_swift;
  if (strcmp(name, "toml") == 0) return q_toml;
  if (strcmp(name, "typescript") == 0) return q_typescript;
  if (strcmp(name, "xml") == 0) return q_xml;
  if (strcmp(name, "yaml") == 0) return q_yaml;
  return NULL;
}
