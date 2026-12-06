# Phase 7 — Markdown

Branch `phase-7-markdown`. PLAN section 8, Phase 7 (with 6 Markdown, 3.11 preview images, 3.12 memory, 7 budgets).

## What was built

- **Editing aids** (EditorCore `MarkdownEditing.swift`; app `EditorView+Markdown.swift`). Active when the document's
  syntax is Markdown. Each command is one undo step. When a command does not apply, the key keeps its normal
  behavior.
  - `MarkdownLinePrefix` parses the start of a line: `>` quote markers, indentation (tab stops of 4), bullet
    (`-*+`) or ordered (`1.`/`1)`) marker, and task box. `* * *` and `- - -` are thematic breaks, not items.
  - **Return** continues list items, task items (new box unchecked) and quotes, and splits the item at the caret.
    Return on an empty item ends the list and keeps the quote. A nested empty item moves out one level instead.
    A quote with no text ends the quote.
  - **Renumbering.** Ordered items below the edit are renumbered, run by run: nested runs count separately, and a
    run that starts with a moved item starts at 1. A run whose first two items have the same number keeps that
    number on every item (the "1. 1. 1." style).
  - **Tab / Shift-Tab** on list items (a caret or a multi-line selection). Tab nests the items under the item
    above, at its text column. Shift-Tab moves them out to the parent's column. Both renumber. Tab on a line that
    is not a list item inserts a tab, as before.
  - **Format menu:** Bold ⌘B (`**`), Italic ⌘I (`_` inserted; `_` and a single `*` are recognized when
    removing), Inline Code ⇧⌘C, Link ⌘K, Increase/Decrease Heading Level ⌃⌘= / ⌃⌘-, Toggle Checkbox ⇧⌘X.
    - Toggles remove markers that sit just inside or just around the selection. Otherwise they wrap the selection.
      They work at every cursor.
    - A caret gets an empty pair with the caret inside it, or loses an empty pair around it.
  - **Link:** a selection becomes `[sel](|)`, a selected URL becomes `[|](url)`, a selected `[text](url)` becomes
    `text`, and a caret becomes `[|]()`.
  - **Paste a URL over a selection** (http, https, mailto or ftp, one line) inserts `[selection](url)`.
  - **Headings:** Increase adds a `#` (plain text becomes `# `, at most 6 levels). Decrease removes one (`# `
    becomes plain text).
  - **Checkbox:** `[ ]` ↔ `[x]`. A list item without a box gets `[ ] `, and a plain line becomes `- [ ] `.
  - **Go › Go to Heading…** opens the palette with `#`. The heading list itself came in Phase 4.
  - Each command reads at most 2000 lines around the edit, never the whole document. Return in a 100k-item list
    takes 1.7 ms in core (release).
- **Rendering** (new `MarkdownCore` target in the EditorCore package, `MarkdownRenderer.swift`):
  - cmark-gfm through SwiftPM: `swiftlang/swift-cmark` 0.9.0 (the `gfm` line), products `cmark-gfm` and
    `cmark-gfm-extensions`.
  - Extensions: table, strikethrough, autolink, tagfilter and tasklist, plus footnotes. Options: `UNSAFE` (raw HTML
    passes through; see deviations) and `VALIDATE_UTF8`.
  - `MarkdownRenderer.blocks` renders each top-level node separately, with its source lines from cmark's source
    positions. All footnote definitions are rendered together, so they share one `<section>`. The blocks joined
    equal the whole-document HTML.
  - `MarkdownBlockDiff`: one run of blocks replaced, plus a uniform line shift for the unchanged blocks below.
- **Preview pane** (app `MarkdownPreview.swift`, `MainWindowController+Preview.swift`):
  - View › Show Markdown Preview (⌥⌘P), to the right of the editor at half the width. It follows the active tab
    and shows a message for non-Markdown documents and for documents over 5 MB.
  - **Lazy and torn down:** the `WKWebView` is created on first show. Closing the pane releases it with its
    script handlers, and WebKit's content and networking processes exit (measured below).
  - **Updates:** debounced at 100 ms. The text snapshot (`PieceTree`, `Sendable`) is copied, rendered and diffed on
    a background queue. The main thread only hands the diff to the page (0.4 ms for 1 MB).
    - The first render loads the page. Later renders call `ceApply` (insert/remove block `<div>`s, shift the line
      tags) through `callAsyncJavaScript` in the app's own content world.
  - **JavaScript:** page JavaScript is off (`allowsContentJavaScript = false`). The app's script (block updates,
    scroll sync) runs in a separate `WKContentWorld`, which page content cannot reach.
  - **Remote loads:**
    - Blocked by a content rule list (block everything, then allow `ce-file:`, `data:` and `about:`). The list is
      compiled once and looked up by identifier after that. The page is not rendered until the list is attached.
    - A Content-Security-Policy `<meta>` blocks the same loads as a second layer.
    - Navigation is limited to the page's own load and in-page fragment links (footnotes). Clicked
      http/https/mailto links open in the default app; every other navigation is refused, including a raw-HTML
      `<meta http-equiv="refresh">`.
    - Non-persistent website data store.
  - **Images:** a `ce-file:` URL scheme handler serves files only from inside the window's open folder. Paths are
    resolved, `..` and symbolic links included, and must stay under the folder's real path. Files are read off
    the main thread, up to 64 MB. The page base URL is the document's directory, so relative paths work. Opening
    or closing a folder reloads the page.
  - **Scroll sync, both ways:** the editor's top line (fractional) maps to the block that contains it, and to a
    position inside that block in proportion. Page scroll events report the source line back.
    - Echoes are suppressed. The page ignores the scroll event at the position the app just set. The editor does
      not report scrolls it makes to follow the page.
  - Light and dark stylesheet (`prefers-color-scheme`).
- **Tests:**
  - **MarkdownCore** (`MarkdownRendererTests`, 10):
    - cmark-gfm's own spec files run through `MarkdownRenderer.blocks`, joined and compared exactly (as its
      runner does with `--no-normalize`): `spec.txt` (670 examples, per-example extensions as listed),
      `extensions.txt` (30), `regression.txt` (26).
    - Source lines, footnote grouping, tag filter and task lists, invalid UTF-8.
    - Diffs, including 300 random edits where the diff applied to the old blocks equals the new blocks.
  - **EditorCore** (`MarkdownEditingTests`, `MarkdownLinePrefixTests`, 17): every aid above, undo as one step,
    CRLF, a 100k-item list, overlapping wrap markers across selections refused.
  - **App** (`MarkdownTests`, 17):
    - Return, Tab and Shift-Tab, format commands and their menu validation, paste URL.
    - Preview: render and block patch (a marked unchanged block keeps its DOM node, line tags shift), 100 ms
      debounce, page JavaScript off (`onerror` handler, `<script>`), images only from the open folder (`..` and
      absolute paths outside are refused), no images without a folder, size limit and non-Markdown messages, lazy
      creation and release of the `WKWebView`, scroll sync both ways, raw HTML cannot navigate the page, footnote
      links scroll the page.
  - **Remote load test:** the sandbox does not allow the test host to listen on a socket, so `scripts/test.sh`
    starts a loopback HTTP probe (`scripts/tools/fetch_probe.py`). The tests read its request count over HTTP.
    - A page with a Markdown image, a raw `<img>`, a CSS `background:url()` and a `<link rel=stylesheet>`, all
      pointing at the probe: 0 requests with the shipping protection, and 0 with the content rule list alone.
    - Control: with both layers off, the same page makes requests, so the probe does see fetches.
    - Run outside `scripts/test.sh`, these three tests skip.
- **Measurement:** `scripts/measure-markdown.sh` (Release, sandboxed) and `App/Sources/Bench+Markdown.swift`.
  Fixture `markdown-1m.md` (1 MB of numbered sections with headings, inline markup, lists, tasks, quotes, code,
  tables and images) from `scripts/gen-fixtures.sh`.

## Exit criterion status

| PLAN Phase 7 item | Status |
|---|---|
| cmark-gfm spec tests pass through our pipeline | **PASS.** 670 + 30 + 26 examples, exact match (`MarkdownSpecTests`). |
| Cold-start budget unchanged with preview off | **Unchanged** against `main`: median 282 vs 278 ms; gate re-run 276.8 vs 274.9 ms (A/B below). The budget itself (< 120 ms) was already missed before this phase; see Phases 1 and 3. |
| Typing in a 1 MB Markdown file with preview on within the keystroke budget | **PASS.** p99 3.55 ms, max 3.82 ms; gate re-run p99 3.71, max 3.97 ms (budget < 8 ms). |
| A remote image in a document is not fetched | **PASS.** 0 requests at the loopback probe, which does see them when blocking is off. |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (EditorCore 135 Swift Testing + 9 XCTest, MarkdownCore 10, SessionCore 19, app 94 with 0 skipped), from a clean `build/` and `.build/`. |

## Measurements vs budgets

Setup: MacBook Air M3 (Mac15,13), 16 GB, Release build, sandboxed, screen locked. Frames are rendered offscreen and
timed to GPU completion, as in earlier phases. `scripts/measure-markdown.sh build/measure-markdown-4.jsonl`, with
`markdown-1m.md` (1,049,018 bytes, 53,757 lines, 13,873 top-level blocks).

| Metric | Budget | Measured |
|---|---|---|
| Keystroke to frame, preview on, p99 (max), 200 keys | < 8 ms | 3.55 (3.82) ms |
| … 100 keys every 30 ms (no render until a pause), p99 | < 8 ms | 3.59 ms |
| … 100 keys every 150 ms (a render lands between keys), p99 | < 8 ms | 0.92 ms |
| Return in a list item (continuation + renumbering) to frame, p99 | < 8 ms | 1.33 ms |
| Render of 1 MB, background (copy, cmark, diff), mean / p99 | — | 46.0 / 51.8 ms |
| Main-thread hand-off of a render to the page, p99 | — | 0.49 ms |
| Longest main-thread stall during the typing run | — | 9.1 ms |
| Preview open to first rendered page (1 MB) | — | 643 ms |
| Keystroke to frame, same file, preview off (regular file bench) | < 8 ms | p99 3.22 / 3.95 ms (plain / paced with reparses) |
| App footprint: preview off / on / after closing | — | 153.6 / 157.9 / 140.5 MB |
| WebKit processes while the preview is open | — | WebContent 286 MB, GPU 12 MB, Networking 4.9 MB |
| WebKit processes after closing the preview | — | WebContent and Networking exited; the GPU process stayed |
| App bundle | < 20 MB | 14,612 KB (binary 11,796 KB; Phase 6: 14,160 / 11,344) |

- The fast-typing keystroke times (p50 about 2.8 ms) include Phase 6's tree-sitter reparses, which run at that
  pace. The highlight bench on the same file with the preview off gives similar numbers (p50 1.6 ms, p99 3.95 ms).
  The preview adds a cancelled-and-rescheduled work item per key.
- The 286 MB WebContent footprint is WebKit's DOM and layout for 13,873 blocks. It lives in WebKit's own process,
  not in the app's footprint, and it goes away when the preview closes. Typical documents are far smaller. See
  Deferred.
- App footprint numbers are cumulative over the bench: the 1 MB file is open with its syntax tree (about 70 MB
  malloc, Phase 6).

### Gate re-run (commit bee4bf9, after the code-review fixes)

`scripts/measure-markdown.sh build/gate-measure-markdown.jsonl`, same machine and fixture, screen locked:

| Metric | Budget | Measured |
|---|---|---|
| Keystroke to frame, preview on, p99 (max), 200 keys | < 8 ms | 3.71 (3.97) ms |
| … every 30 ms / every 150 ms, p99 | < 8 ms | 3.74 / 1.04 ms |
| Return in a list item to frame, p99 (max) | < 8 ms | 2.14 (4.69) ms |
| Render of 1 MB, background, mean / p99 | — | 47.2 / 54.2 ms |
| Main-thread hand-off, p99 | — | 0.50 ms |
| Longest main-thread stall during typing | — | 9.5 ms |
| Preview open to first rendered page | — | 678 ms |
| Keystroke to frame, preview off, p99 (plain / paced with reparses) | < 8 ms | 3.11 / 4.04 ms |
| App footprint: preview off / on / after closing | — | 153.6 / 158.5 / 117.4 MB |
| WebKit processes while open | — | WebContent 287 MB, GPU 12 MB, Networking 4.8 MB; after closing only GPU stayed |
| App bundle | < 20 MB | 14,612 KB (binary 11,796 KB) |

### Cold start A/B (preview off)

`main` (a6e74d4) and this branch, both Release, launched 10 times each, alternating, with an empty session
(`--bench`, empty window). Measured from process start to the first presented frame.

| Build | Median | Min | Max | Empty-window footprint, median |
|---|---|---|---|---|
| main | 278.2 ms | 270.2 ms | 677.6 ms | 37.8 MB |
| phase-7 | 282.1 ms | 268.2 ms | 400.9 ms | 37.7 MB |
| main, gate re-run | 274.9 ms | 263.9 ms | 720.8 ms | 37.7 MB |
| phase-7 (bee4bf9), gate re-run | 276.8 ms | 258.6 ms | 292.5 ms | 37.7 MB |

- The difference is within run-to-run noise. Nothing in the preview runs at launch, and WebKit was already loaded
  at launch (Sparkle.framework links it).
- Both builds miss the PLAN 7 budget (< 120 ms), as in Phases 1 and 3, with the screen locked. Both also read
  37.7 MB for the empty window, against 34.5 MB in Phase 6. The drift is the same on `main`, so it comes from the
  machine state, not from this phase. The Phase 9 release gate has to look at both again.

## Deviations from PLAN

- **cmark-gfm package:** `swiftlang/swift-cmark` (Apple's SwiftPM packaging of github/cmark-gfm, the `gfm` line),
  one of the allowed upstreams. Pinned exactly at 0.9.0.
- **Raw HTML is rendered** (`CMARK_OPT_UNSAFE`) with GFM's tag filter. That matches GitHub and the spec tests.
  Page JavaScript is off, remote loads are blocked and navigation is refused, so raw HTML cannot run code or reach
  the network.
- **A Content-Security-Policy in addition to the content rule list.** PLAN names only the rule list. The CSP is a
  second, independent layer, and the tests show the rule list blocks remote loads on its own.
- **Images:** only from the window's open folder. The PLAN 4/6 "one-time folder grant" for a single opened file
  is not built (deferred). Without a folder, local images do not load.
- **Scroll sync granularity:** top-level blocks, with a proportional position inside a block. Nested source
  positions (list items, table rows) are not used.
- **Italic inserts `_`** so that it never looks like half of a bold `**`.
- **Heading level** commands count `#`s: "Increase" goes from text to H1 to H6, "Decrease" goes back. PLAN says
  only "heading level up/down".
- **Fenced code blocks are not detected by the editing aids.** A line in a code block that looks like a list item
  continues on Return. Renumbering also looks at most 2000 lines around the edit, so a longer list is renumbered
  only within that window.
- **Preview layout:** a fixed half-width split with no draggable divider. Whether the preview is open is not
  stored in the session.
- **Editor-side Markdown styling** (PLAN 6 first bullet: bold headings, dimmed markup) is unchanged from Phase 6.
  Headings and markup are colored by the tree-sitter query, but the renderer has one font weight.

## Deferred

- One-time folder grant for images next to a single opened file (PLAN 4 File access, 6).
- Bold headings in the editor (needs a bold face in the glyph atlas).
- Preview pane width (divider) and preview state in the session manifest.
- Fenced-code awareness for Return/Tab and renumbering past the 2000-line window.
- WebContent memory for very large documents: 286 MB for 1 MB of Markdown. Possible later steps:
  - a lower preview limit than 5 MB;
  - rendering only blocks near the viewport;
  - `content-visibility: auto` on blocks (not measured).
- The WebKit GPU process stays after the preview closes (WebKit's lifetime, not ours). It is 12 MB.
- Render time for 1 MB is about 46 ms in the background, so the preview lags by about 150 ms after the last key.
  Rendering only the changed region is possible, but block boundaries make it non-trivial.
- Links between documents (`[x](other.md)`) are refused; they could open the file in a tab.
- Phase 6 cold-start and empty-window memory budgets: unchanged here, still to be addressed (release gate).

## Manual checks (not done; need a person)

- Look of the preview, light and dark, on a visible display. All runs here were with the screen locked.
- Scroll sync feel with a trackpad, both directions, on a real display.
- Japanese IME and emoji picker in a Markdown document. Return while composing must commit the text, not continue
  the list. In code, Return during composition goes to `insertText`, not `insertNewline`, but this was not tried
  with a real input method.
- VoiceOver reading the preview pane, and the pane's place in the window's key-view order.
- Clicking a web link in the preview opens the default browser.
- Clean-machine install: the content rule list compiles on first use in a new container.
- Notarization (no Developer ID; signing is ad hoc).

Note: the working copy's uncommitted `PLAN.md` edit (multiple windows, phase renumbering) predates this phase and
is not part of this branch's commits.
