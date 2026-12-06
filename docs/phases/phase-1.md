# Phase 1 — MVP editor

Branch `phase-1-mvp`. PLAN section 8, Phase 1 (with 3.2, 3.5, 3.9, 3.10, 4 File access).

## What was built

- **Precompiled shaders.** `App/Sources/Shaders.metal` is compiled by Xcode into `default.metallib` and loaded with
  `makeDefaultLibrary()`; runtime shader compilation from Phase 0 is gone (Phase 0 notes updated).
- **EditorCore** (all unit-tested with `swift test`):
  - `Encoding.swift`: detection (BOM, UTF-16 by zero-byte pattern, UTF-8 validation of the first 1 MB,
    Windows-1252 last) and streaming transcoders. Only lossless encodings: UTF-8 keeps invalid bytes, UTF-16 keeps
    unpaired surrogates as WTF-8, Windows-1252 maps its five undefined bytes to C1 controls, ISO Latin-1 maps
    every byte.
  - `DocumentIO.swift`: `load` (BOM dropped from the text and remembered; large non-UTF-8 files transcoded into a
    container scratch file and mapped; NUL bytes flag read-only) and `write` (streamed, encoded, fsync).
  - `LineEnding.swift`: detection from the first 1 MB, majority style for new lines, normalization for paste.
  - `Search.swift`: literal search with `memmem` over 1 MB windows with overlap, ASCII case folding, next/previous
    with wrap, visible-range matches, cancelable count.
  - `Editing.swift`: undo/redo steps over snapshots (typing and delete runs coalesce; a selection move or a new
    line ends a run; undo names), saved snapshot for dirty state, line index applied to every snapshot (current,
    saved, undo, redo) with sharing kept, word moves, line/column.
- **App**:
  - One window (`MainWindowController`): custom tab bar (`TabBarView`: dirty dot, close on hover, middle-click
    close, drag to reorder, overflow menu), optional find bar, one `EditorView` shared by all tabs with per-tab
    scroll state, status bar. Tabs opened together load lazily: only the activated one is read.
  - `Document`: open via `DocumentIO` (large files cloned into the container as before), atomic save
    (`itemReplacementDirectory` + fsync + `replaceItemAt`, inside `NSFileCoordinator` so the document's own
    presenter is not notified; writes through symlinks to their target; permissions kept), Save As via
    `NSSavePanel`, unrepresentable characters select the first offender and offer UTF-8, Reopen with Encoding
    (one undo step), `NSFilePresenter` (clean documents reload as one undo step; dirty ones get a
    "Keep My Changes / Reload" sheet; moves update the tab; deletions keep the text as unsaved).
  - Editing: `doCommand(by:)` covers character, word, line, paragraph, page and document moves and selections,
    word/line deletes, select word/line, scroll commands; double/triple click; undo/redo with menu titles;
    cut/copy/paste (pasted line breaks take the document's style; new lines use the majority style).
    Read-only documents beep on edits.
  - Find bar: as-you-type literal search from the selection, Return/Shift-Return, Cmd-G/Shift-Cmd-G, Cmd-E,
    match case toggle, background search and match count (cancelable, debounced after edits), highlights only in
    the shaped visible segments.
  - Status bar: Ln/Col (Col in code points; "—" before the line index or past 1 MB into a line), selection size,
    Read-only / Deleted on disk / Changed on disk / Large file, line endings ("Mixed (LF)"), encoding.
  - Light/dark: editor theme follows the effective appearance (Phase 0); tab, find and status bars use system
    materials and colors.
  - Open Recent: AppKit's recent-documents menu, routed to tabs by an `NSDocumentController` subclass.
  - Quit and window close ask about unsaved changes (no hot exit until Phase 2).
- **Scripts**: `gen-fixtures.sh` also writes `Fixtures/encodings/` (14 files incl. a 12 MB UTF-8 CRLF and a 19 MB
  UTF-16 LE file); `spikes.sh` adds a sandboxed save spike; the bench (`measure.sh`) adds keystroke timing.

## Exit criterion status

| PLAN Phase 1 item | Status |
|---|---|
| Round-trip corpus (UTF-8, UTF-8 BOM, UTF-16 LE/BE with and without BOM, Latin-1, Windows-1252 incl. all 128 high bytes, CRLF, CR, mixed endings, invalid UTF-8, lone UTF-16 surrogates, empty, NUL) opens and saves byte-identical | PASS: `RoundTripTests` (EditorCore, generated corpus + `Fixtures/encodings/` when present, small and >8 MB mapped/transcoded paths) and `DocumentTests.testCorpusOpensAndSavesByteIdentical` (app, through the real atomic save) |
| Same under the sandbox for a file outside the container (file-only grant) | PASS: `scripts/spikes.sh` save spike: UTF-16 LE CRLF file saved unchanged byte-identical with a new inode (atomic replace), edit saved, restored byte-identical |
| External change picked up | PASS: coordinated writes (unit tests) and an uncoordinated `printf >>` in the sandboxed spike reloaded the clean document |
| All tests pass | PASS: `scripts/build.sh`, `scripts/test.sh` (62 EditorCore tests, app unit + perf tests) |
| Used as daily editor for a week | MANUAL, not claimed |

## Measurements vs budgets

Release build, sandboxed, `scripts/measure.sh` three runs (run 1 / 2 / 3), MacBook Air M3 (same machine as Phase 0),
macOS 26.7.3. **Screen locked**, so frames render offscreen (GPU completion metric, as in Phase 0).

| Metric | Budget | Measured | Result |
|---|---|---|---|
| Open 1 GB file to first painted frame | < 100 ms | 70.2 / 57.6 / 62.2 ms | PASS (see note 1) |
| Open 500 MB single-line file to first frame | < 100 ms | 44.8 / 46.2 / 43.8 ms | PASS |
| 1 GB line index complete | < 1 s | 313 / 302 / 308 ms | PASS |
| Jump to end, 1 GB | < 16 ms | 0.64 / 0.62 / 1.29 ms | PASS |
| Keystroke to encoded frame, 1 GB file, p99 (200 keys) | < 8 ms | 2.29 / 2.40 / 1.97 ms (max 9.9 / 9.3 / 7.1; 1/1/0 keys over 8.3) | PASS (p99) |
| Keystroke to encoded frame, 500 MB single line, p99 | < 8 ms | 9.52 / 9.60 / 9.99 ms (p50 ~5.2 ms) | **FAIL** (note 2) |
| Scroll CPU frame time, 1 GB, p95 / max | < 2 ms | p95 2.42 / 2.34 / 2.27, max 4.44 / 4.15 / 4.65 ms | **FAIL** (unchanged from Phase 0) |
| Scroll, no frame > 8.3 ms (CPU) | — | 0 frames over in all runs | PASS (CPU); on-screen not measured |
| Memory, empty window (settled) | < 35 MB | 34.2 / 33.3 / 33.4 MB | PASS (barely, now with tab/status bars) |
| Memory, 1 GB open, after scroll | < 80 MB | 56.6 / 56.7 / 57.0 MB (runs without typing); 60.4 / 60.7 / 60.6 MB after the typing test | PASS (note 1) |
| Memory, 1 GB + 500 MB open, after scroll and typing | — | 84.6 / 81.3 / 80.1 MB | — (4 MB add-buffer chunk + undo per typed-in doc) |
| Cold start to first frame (process start to frame) | < 120 ms | 233 / 227 / 175 ms | **FAIL** (Phase 0: 542 / 137 / 208) |
| Shader library load + pipeline | — | 65.9 ms on the first launch after a build (GPU binary compile, then cached), 1.3–1.9 ms after | — |
| App bundle size | < 20 MB | 4.3 MB | PASS (no grammars yet) |

EditorCore benchmarks (`EDITORCORE_PERF=1 swift test -c release`, 256 MB in memory, needle at the end):
literal count 137 ms (case-sensitive) and 251 ms (case-insensitive), i.e. about 0.55 s and 1.0 s per GB, single
thread; UTF-16 encode 615 ms (about 2.4 s per GB).

Notes:
1. **Why 1 GB paint and footprint improved.** Phase 0 opened each file in a new window; Phase 1 opens files as tabs in
   the existing window, so "open to first paint" no longer includes window creation, and there is one drawable pool
   instead of one per window. Same machine and fixtures; the comparison is not like-for-like.
2. **Long-line typing.** Typing into the 500 MB single line reshapes the visible 4 KB segments (Phase 0: ~2.4 ms per
   4 KB segment), two to three per frame. Fix: shape only the visible part of a segment or shrink segments; owned by
   Phase 3/4 with the long-line work.

Gate re-verification (2026-12-06, clean `build/`, same machine, screen locked): `scripts/build.sh` and
`scripts/test.sh` pass (62 EditorCore tests, 34 app tests); regenerated `Fixtures/encodings/` is byte-identical to
the previous one and round-trips; save spike passes. `scripts/measure.sh` three runs: 1 GB first paint
80.7 / 55.0 / 57.9 ms, 500 MB first paint 47.7 / 44.7 / 30.6 ms, line index 314 / 313 / 309 ms, 1 GB keystroke p99
1.59 / 3.71 / 2.28 ms, 500 MB keystroke p99 9.55 / 8.66 / 9.58 ms (FAIL, as above), scroll CPU p95
2.27 / 2.34 / 2.34 ms, max 5.3 / 4.2 / 5.2 ms (FAIL, as above), empty window 33.7 / 33.8 / 33.7 MB, 1 GB after scroll
and typing 61.0 / 61.2 / 60.5 MB, both files 81.1 / 82.0 / 85.6 MB, cold start 161 / 225 / 177 ms (FAIL, as above).
EditorCore benchmarks unchanged (137 / 251 / 609 ms).

## Deviations from PLAN

- **One editor view per window, not per tab.** A hidden per-tab `CAMetalLayer` keeps its drawables (about 11 MB each
  on a large Retina window); one view with per-tab scroll state keeps one drawable pool and one glyph cache. The
  shaped-line cache is purged on tab switch, which covers PLAN 3.12's "inactive tabs drop shaped lines after 30 s".
- **No `NSString.stringEncoding(for:…)` step in detection.** It can suggest encodings (Shift-JIS, MacRoman, …)
  EditorCore cannot transcode losslessly, and EditorCore avoids Foundation. Detection is BOM → UTF-16 pattern →
  UTF-8 → Windows-1252; Reopen with Encoding covers the rest of the supported set. Added: UTF-16 without BOM.
- **Large non-UTF-8 files transcode synchronously during open, without progress.** PLAN 3.9 asks for streamed with
  progress; streaming to a container file is done, the background task and progress UI are Phase 3. A 1 GB UTF-16
  file would block for seconds (measured encode speed about 2.4 s/GB; decode is similar work).
- **After save, the tree is not re-cloned and reset to one piece** (PLAN 3.2). Undo snapshots keep referencing the
  old sources, which stay valid; the reset belongs with the large-tier journal and streaming save (Phase 3).
- **Security-scoped bookmarks are not stored yet** (PLAN 4 File access): the session manifest is Phase 2. URLs are
  accessed with `startAccessingSecurityScopedResource` and balanced on tab close; Open Recent relies on AppKit's
  recent-documents list.
- **CR-only line endings** are detected, preserved and shown in the status bar, but the view breaks lines on LF
  only, so a CR-only file displays as one line.
- **Deferred commands:** line-ending conversion and Save with Encoding (PLAN 3.9); unrepresentable characters on
  save offer UTF-8 instead.
- **Find previous** returns the last match of a forward, non-overlapping scan of each window (can differ from a true
  reverse search for self-overlapping needles such as "aa" in "aaa").

## Deferred

- Phase 2: bookmarks in the session manifest, hot exit (quit currently prompts).
- Phase 3: background transcoding with progress, post-save re-clone, file-backed add buffer, original-file
  truncation safety for the uncloned fallback, long-line keystroke budget.
- Phase 4: regex and replace, parallel search, go to line.
- Phase 8: tab bar accessibility and full keyboard access, Services, Look Up, drag and drop of text and files
  (PLAN 3.5 hand-built items), mouse-drag autoscroll and word-wise drag after double-click.
- Status bar syntax field (Phase 6).

## Signing

Unchanged from Phase 0: Debug and Release ad-hoc with `App/CleanerEdit-AdHoc.entitlements`; Distribution prepared
for Developer ID, not run.

## Manual checks (not claimed)

1. Daily use for a week (PLAN exit criterion).
2. Visual check with the screen unlocked: tab bar, find bar, status bar and editor in light and dark mode, Increase
   Contrast and Reduce Transparency (only an offscreen snapshot of the AppKit chrome was inspected; the Metal
   editor content cannot be captured while locked).
3. Open Recent after a relaunch in the sandboxed Release build: the file opens and can be saved without a panel.
4. Save to a file on another volume (USB/SMB): `itemReplacementDirectory` and `replaceItemAt` behavior.
5. External edits from other editors (Xcode, BBEdit, `vim` with backup-and-rename) while a tab is clean, dirty and
   inactive; rename and delete in Finder while open.
6. Japanese IME, emoji picker, press-and-hold accents and VoiceOver (carried over from Phase 0), now inside tabs.
7. Re-run `scripts/measure.sh` with the screen unlocked (present timing; keystroke and scroll on screen).
