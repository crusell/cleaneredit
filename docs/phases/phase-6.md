# Phase 6 — Highlighting

Branch `phase-6-highlighting`. PLAN section 8, Phase 6 (with 3.7 highlighting, 3.4 minimap, 3.12 memory, 7
budgets).

## What was built

- **tree-sitter** 0.26.13 through SwiftPM from github.com/tree-sitter/tree-sitter (C API, `TreeSitter` product),
  used by EditorCore only.
- **Grammars** (`Vendor/tree-sitter-grammars`, made by `scripts/vendor-grammars.sh`): pinned upstream `parser.c`,
  scanners, licenses and `highlights.scm` for all 22 PLAN languages, plus Markdown inline and TSX. Pins, sources and
  every change are in `Vendor/tree-sitter-grammars/README.md`. One C target, `CTreeSitterGrammars`.
  - Parse tables over 256 KB are stored LZFSE-compressed (`tables/*.lzfse`, 2 MB for all) and embedded with
    `#embed`. On first use of a language they are decompressed into the app container's `Caches/Grammars` and
    mapped read-only (clean pages, as in the binary). Without that the grammars alone were about 36 MB.
- **Detection** (EditorCore `Syntax.swift`): extension, known file names (`Gemfile`, `.zshrc`…), then the `#!`
  line (including `env -S`, version suffixes). View › Syntax overrides it (Automatic, Plain Text, each language).
  The status bar shows the language, or "(not highlighted)" over the limit.
- **Highlighter** (EditorCore `Highlighter.swift`):
  - Parses through `TSInput` reading piece-tree chunks directly (no copy of the text).
  - `update(_:)` per edit: finds the changed range between snapshots (chunk pointer equality skips shared
    pieces), applies `ts_tree_edit` to the current tree and schedules an incremental reparse on a background queue.
    The edited old tree is used until the new one is delivered on the main queue (`onUpdate`), so colors shift with
    the edit at once and settle when the reparse lands. Edits during a parse are folded into the next one.
  - `kinds(in:)` runs the highlight query over a byte range only (`ts_query_cursor_set_byte_range`). Captures are
    painted in pattern order, later patterns winning, as tree-sitter-highlight does. Predicates `eq?`, `match?`,
    `any-of?` and their `not-`/`any-` forms (regexes on the Phase 4 PCRE2 engine).
  - Markdown: block grammar, then the inline grammar on the `inline` ranges in view (included ranges), cached per
    snapshot.
  - Thresholds: off above 20 MB (`sizeLimit`); lines over 10 KB are not colored (`lineLimit`).
  - `purge()` drops the tree; the next `update` parses from scratch.
- **Capture → kind mapping** (`HighlightKind`, 20 kinds + plain): longest dotted prefix of the capture name, so
  upstream names in tree-sitter, nvim and Helix styles all map. Unknown names and `@_helpers` are ignored.
- **App:**
  - `LineShaper` glyphs carry their UTF-8 byte offset; `EditorView.makeQuads` colors each glyph by its byte's kind.
  - `HighlightReader` (`Highlighting.swift`): one query per frame over the span of the visible lines, kept while
    text and tree are unchanged.
  - Light and dark syntax palettes (`EditorView.Theme.syntax`), and a dimmer set for the minimap.
  - Minimap runs split where the kind changes and use the syntax colors. One query covers the strip when it is
    rebuilt.
  - Memory (PLAN 3.12): a tab inactive for 30 s drops its tree; memory pressure drops the trees of all inactive
    tabs. The tree is reparsed when the tab is shown again. Closing a document drops its highlighter.
  - No highlighting for read-only (still loading) documents or above the limit.
- **Tests:**
  - EditorCore `HighlighterTests`: every query compiles; golden files for all 23 samples
    (`Tests/EditorCoreTests/Highlight/sample.*` → `.golden`, regenerate with `UPDATE_GOLDENS=1`), each also
    checked for no parse errors and at least 4 distinct kinds; random incremental edits equal a fresh parse; the
    edited tree shifts colors before the reparse; background delivery; changed range; size limit; purge; detection.
  - App `HighlightingTests` (7): glyph colors, recolor after typing, plain text and long lines, size threshold,
    detection from the file name, dropped tree reparsed, minimap colors.
  - `HighlightPerfTests` (EditorCore, `EDITORCORE_PERF=1 swift test -c release --filter HighlightPerfTests`).
- **Measurement:** `scripts/measure-highlight.sh` (Release, sandboxed) and `App/Sources/Bench+Highlight.swift`.
  Fixtures `source-10m.{swift,c,js}` (10 MB of valid source each) from `scripts/gen-fixtures.sh`.

## Exit criterion status

| PLAN Phase 6 item | Status |
|---|---|
| Golden-file highlight tests pass for every language | **PASS.** 23 samples (22 languages + TSX), `testGoldenFiles`. |
| Keystroke budget (p99 < 8 ms) holds in a 10 MB source file | **PASS.** p99 0.54 / 0.85 / 0.55 ms (Swift / C / JS) while typing with background reparses. |
| App bundle < 20 MB | **PASS** for arm64: 13.8 MB (14,156 KB; binary 11,340 KB). See deviations for universal. |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (EditorCore, SessionCore, app). |

## Measurements vs budgets

Setup: MacBook Air M3 (Mac15,13), 16 GB, Release build, sandboxed, screen locked (frames rendered offscreen and
timed to GPU completion, as in earlier phases). `scripts/measure-highlight.sh build/measure-highlight-4.jsonl`.

Highlight bench per file (after the regular per-file bench): drop the tree and time a full parse; then 200 keys in
the middle of the file, one every 30 ms (every 10th a newline), so reparses land between keys as in real typing;
then 50 frames with a fresh highlight query vs 50 cached; then 300 scroll frames.

| Metric | Budget | Swift 10 MB | C 10 MB | JS 10 MB |
|---|---|---|---|---|
| Keystroke to frame, p99 (max) | < 8 ms | 0.54 (1.03) ms | 0.85 (1.02) ms | 0.55 (0.78) ms |
| Frame repainting when a reparse lands, p99 | < 8.3 ms | 0.49 ms | 0.34 ms | 0.32 ms |
| Frame with a fresh query of the visible lines, p99 (max) | < 8.3 ms | 0.70 (1.46) ms | 0.55 (5.07) ms | 0.66 (1.01) ms |
| Scroll, CPU frame p99 (max) | < 8.3 ms | 1.58 (4.34) ms | 1.19 (3.71) ms | 1.41 (2.95) ms |
| Incremental reparse (background), mean / p99 | — | 13.9 / 16.6 ms | 17.1 / 24.8 ms | 20.8 / 28.8 ms |
| Full parse (background) | — | 1.27 s | 0.77 s | 0.90 s |
| Tree, malloc bytes in use | — | 427 MB | 257 MB | 368 MB |
| Footprint with tree (settled) | — | 184 MB | 451 MB | 574 MB |
| Regular file bench, keystroke p99 (highlighting on) | < 8 ms | 1.97 ms | 2.10 ms | 2.20 ms |

- Footprint is cumulative: the three files are open in one window, earlier tabs' trees are still alive (they drop
  after 30 s inactive). The Swift footprint (184 MB) is below its tree's malloc bytes (427 MB): the tree was built
  minutes earlier and its pages were compressed (phys_footprint counts compressed size). Freed tree memory stays in
  `MALLOC_SMALL` and is not returned by `malloc_zone_pressure_relief`, as noted in Phase 5.
- EditorCore (`HighlightPerfTests`, release): parse from the piece tree 1299 / 801 ms (Swift / C) against
  1315 / 791 ms from one contiguous string, so `TSInput` over chunks costs nothing measurable. 3.8M / 3.0M nodes.
  Query of 2 KB: 0.16 / 0.12 ms median; 32 KB: 2.3 / 1.7 ms.
- Bundle: 14,156 KB (`du -sk`), binary 11,340 KB, arm64 only.
- Empty window footprint 34.5–35.0 MB across runs (budget < 35 MB; Phase 5: 34.3–34.9). Untitled documents create
  no highlighter; grammar code pages are clean.

Two fixes came out of measuring:

- The first version queried 32 KB blocks per frame. In the C and JS files that made keystroke p99 16.7 / 26.7 ms
  (query cost is linear in bytes: 2–3 ms per 32 KB in core, more in the app). Querying only the visible lines
  brought it under 1 ms.
- The bench app was throttled by App Nap (screen locked, app in background): background parses took 4.4 s for C
  (0.8 s in core) and reparses about 110 ms. The bench now holds a `userInitiated`/`latencyCritical` activity while
  it measures. Real use is not affected while the window is visible; a hidden app's reparse is slower, and nothing
  waits for it.

### Regression check

`scripts/measure.sh build/measure-p6.jsonl` (the Phase 1–4 large files, all over 20 MB, so not highlighted):

| Metric | Budget | Measured |
|---|---|---|
| Empty window footprint | < 35 MB | 34.5 MB |
| 1 GB log: open / keystroke p99 / scroll CPU p99 | < 8 ms keystroke, < 8.3 ms frames | 24.3 ms / 1.88 ms / 3.80 ms |
| 1 GB log footprint | < 80 MB | 63.1 MB (minimap on: +1.9 MB) |
| 500 MB single-line JSON: keystroke p99 / scroll CPU p99 | as above | 2.17 / 2.28 ms |
| 2 GB text: keystroke p99 / scroll CPU p99 | as above | 1.18 / 2.97 ms |
| 100 MB minified JS (over the limit): keystroke p99 / scroll CPU p99 | as above | 2.39 / 4.05 ms |
| 256 MB UTF-16: keystroke p99 / scroll CPU p99 | as above | 0.93 / 3.10 ms |

No regressions against Phase 5.

### Gate re-verification

Same machine, from a clean state (`build/`, the generated project and `Packages/EditorCore/.build` removed):

- `scripts/build.sh` passes. `scripts/test.sh` passes: 118 EditorCore + 9 `HighlighterTests` (XCTest),
  19 SessionCore, 77 app (7 `HighlightingTests`). `testGoldenFiles` checks all 23 samples.
- The clean resolve rewrote `originHash` in `Packages/EditorCore/Package.resolved` (pins unchanged); committed.
- `scripts/measure-highlight.sh build/gate-measure-highlight.jsonl`:

| Metric | Budget | Swift 10 MB | C 10 MB | JS 10 MB |
|---|---|---|---|---|
| Keystroke to frame with reparses, p99 (max) | < 8 ms | 0.95 (1.00) ms | 0.71 (0.89) ms | 0.51 (0.84) ms |
| Frame with a fresh query, p99 | < 8.3 ms | 0.99 ms | 0.71 ms | 0.55 ms |
| Scroll, CPU frame p99 | < 8.3 ms | 1.56 ms | 1.64 ms | 1.77 ms |
| Regular file bench, keystroke p99 | < 8 ms | 1.27 ms | 2.13 ms | 1.98 ms |
| Footprint with tree (cumulative) | — | 211 MB | 479 MB | 596 MB |

- Bundle 14,160 KB, binary 11,344 KB (arm64). Empty window footprint 34.7 MB.
- `HighlightPerfTests` (release): parse 1303 / 800 / 907 ms (Swift / C / JS), tree 427 / 257 / 368 MB malloc.

## Deviations from PLAN

- **Grammars are vendored, not SwiftPM dependencies.** Their manifests pull a third-party package
  (ChimeHQ/SwiftTreeSitter) and copy queries as 22 resource bundles; five repositories ship no `parser.c` at the
  root (SQL none in git, taken from the release tarball with a pinned sha256). The tree-sitter runtime itself is a
  SwiftPM dependency. Details in the vendor README.
- **Parse tables compressed and mapped from Caches.** Compiled as is, the grammars put the bundle far over 20 MB.
  Costs: first use of a language decompresses its tables (once per cache), and a cache directory in the container.
- **Kotlin** comes from fwcd/tree-sitter-kotlin (no grammar in the tree-sitter orgs).
- **TSX** is a 23rd grammar variant (TypeScript's own), used for `.tsx`.
- **Precedence:** later query patterns win (tree-sitter-highlight's rule). One local pattern is appended for JSON
  keys, since its upstream query lists the key pattern first.
- **Memory:** a tree costs about 25–40 bytes per source byte (257–427 MB for 10 MB). PLAN 3.12 says reparse is
  "cheap under the 20 MB highlight limit"; a 20 MB file can hold close to 1 GB of tree. The 20 MB threshold is kept
  as PLAN specifies, and PLAN 7 has no budget for it; trees of inactive tabs are dropped after 30 s and on memory
  pressure. Lowering the threshold or highlighting very large files from a partial tree is a decision for later.
- **Universal build:** only arm64 is built and measured. An x86_64 slice would roughly double the 11 MB binary and
  likely pass 20 MB.
- **The syntax override is not stored in the session** (PLAN 5 lists syntax per tab in the manifest).
- **No language injections:** HTML `<script>`/`<style>`, Markdown code fences, PHP's HTML text are colored by the
  outer grammar only.

## Deferred

- Language injections (above).
- Syntax override in the session manifest.
- Universal (x86_64) build and its bundle size.
- Tree memory: a threshold decision, or highlighting files near 20 MB without holding a full tree.
- The first query of a language in a session can take tens of milliseconds (83 ms seen in core for Swift, once);
  not traced.
- Rare main-thread spikes in earlier unthrottled runs (two keystrokes at 51 ms in C and JS, before the App Nap fix);
  not seen in the final run.
- Settings for theme colors (Phase 9).
- Re-running `scripts/vendor-grammars.sh` from a clean checkout to confirm a byte-identical result (it fetches from
  the network).

## Manual checks (not done; need a person)

- Visual check of syntax colors on screen, light and dark, for all languages and in the minimap. Measurements ran
  with the screen locked.
- Keystroke latency and scrolling on a real display with the window visible (present timing, 120 Hz).
- VoiceOver reads the text unchanged with highlighting on.
- Japanese IME and emoji picker in a highlighted file (marked text over colored glyphs).
- Clean-machine install: grammar cache created in the container on first open.
- Notarization (no Developer ID; signing is ad hoc).
