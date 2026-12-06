# Phase 4 — Power editing

Branch `phase-4-power-editing`. PLAN section 8, Phase 4 (with 3.4 minimap, 3.5 multiple cursors and IME, 3.8
search and replace, 3.10 command palette, 7).

## What was built

- **Multiple cursors** (EditorCore `Editing.swift`, app `EditorView+MultiCursor.swift`, `EditorView+Input.swift`):
  - `SelectionSet` keeps selections sorted and merged, with a primary one. Undo steps store the full set before
    and after.
  - Every edit is a bulk edit. `EditBuffer.apply(ranges:arena:slices:)` calls `PieceTree.replacing`, which appends
    the arena to the add buffer once. Above 16 ranges it rebuilds the piece list in one pass instead of editing
    range by range. `EditMap` maps old offsets to new ones.
  - Typing, delete commands, word/line/vertical moves, Esc (back to one cursor) and the clipboard all apply to
    every cursor. Copy joins selections with newlines. Paste gives one line per cursor when the counts match.
  - Commands:
    - Add Cursor Above/Below (⌃⇧↑/↓)
    - Split into Lines (⇧⌘L)
    - Add Next Occurrence (⌘D, searched in the background)
    - Select All Occurrences (⌃⌘G)
    - Single Selection
    - Cmd-click adds a cursor; Option-drag makes a column selection
  - **IME:** composition happens at the primary cursor. Marked text and the commit are mirrored to the other cursors
    (PLAN 3.5).
  - Secondary carets are Metal quads. The primary caret stays the blinking layer.
- **PCRE2 search** (`Regex.swift`, `TextSearch.swift`):
  - Patterns are compiled with UTF, UCP, MULTILINE, MATCH_INVALID_UTF and newline ANYCRLF. JIT is used for both
    complete and partial-hard matching.
  - Limits: match limit 10M, depth limit 1M, heap 64 MB. A pattern that hits them reports "Pattern too expensive".
  - The tree is scanned in 4 MB windows with lookbehind context. A partial-hard match grows the window by 4x, up to
    16 MB.
  - Window edges snap to code point starts and never split a CR LF, so results match a whole-buffer scan. This is
    checked by reference tests on fragmented trees with tiny windows.
  - `TextSearch` puts the literal engine (`memchr` + `memcmp`) and the regex engine behind one API:
    - next and previous match, searching outward from the cursor and wrapping
    - match highlighting for visible ranges; this returns nil when it would cost too much
    - parallel chunked `count` and `allMatches` on a bounded task group (one worker per active core), with in-order
      fix-ups at chunk boundaries
    - every search is cancelable
  - Find bar:
    - regex toggle and replace row (Find and Replace ⌥⌘F)
    - Replace, Replace All, and Select All Matches (Option-Return)
    - the count shows "N+" while chunks come in
    - invalid patterns show the PCRE2 message and offset
  - Templates: `$n`, `${n}`, `\1`–`\9`, `$$`, `\n`, `\t`, `\\`.
- **Replace All** (`ReplaceAll.swift`, `Document.replaceAll`):
  - The matches are counted first (parallel). Up to 100k, the edits are collected in parallel and applied as one
    transaction of piece edits.
  - Above 100k matches, the replaced text is streamed in document order into `buffers/replace-XXXXXXXX.orig`
    (512 KB chunks, at most one per worker in flight). Newline counts are taken during the write. The file is
    fsynced and mapped, and the tree is reset to it with the old add buffer.
  - Chunk output buffers and the literal engine's window buffers from 256 KB up live in their own mapped pages
    (`PageBuffer`), not in malloc. See "Memory after Replace All" below.
  - Either way it is one undo step. The document is read-only while it runs, with "Replacing… N%" in the status bar.
    The operation can be cancelled, and closing the tab cancels it.
- **Command palette** (`CommandPalette.swift`, EditorCore `Fuzzy.swift`):
  - ⇧⌘P opens it. Plain text fuzzy-filters open tabs and every main-menu command, showing their shortcuts. Matched
    characters are bold.
  - `:line[:column]` goes to a position (Go to Line ⌘L opens the palette with `:`).
  - `#` lists Markdown ATX headings, skipping fenced blocks.
  - The fuzzy matcher is a small dynamic-programming scorer. It gives bonuses for the start of the text, word starts,
    consecutive runs and matching case.
  - Commands run through the window's responder chain.
- **Minimap** (`Minimap.swift`, PLAN 3.4):
  - Turned on from View › Show Minimap; stored in UserDefaults as `ShowMinimap`, default off.
  - A 110 pt strip drawn in the same Metal pass. Each line is 2 px tall and each byte column 1 px wide, built from
    runs of non-space bytes per line. Lines are never shaped.
  - It scrolls proportionally. The visible region is a translucent box. Search matches and the cursor lines are
    marked.
  - Line runs and marks are cached for visible minimap rows only and invalidated by buffer version or search.
  - Click jumps; drag scrolls.
- **Bench** (`Bench.swift`): a `power` event for the 1 GB log fixture (results below).
- **Tests:**
  - EditorCore, 103 tests in total. New suites:
    - `MultiCursorTests`
    - `RegexSearchTests`: reference comparison across window and chunk sizes, CR LF, invalid UTF-8, empty
      matches, lookbehind, limits, cancel
    - `ReplaceAllTests`: piece edits vs streamed rewrite, file output, chunk output outgrowing its buffer
    - `FuzzyTests`
    - `SingleReplaceTests`
  - Perf tests: 1,000 cursors, parallel regex/literal count, streamed Replace All.
  - App, 62 tests in total (`PowerEditingTests`, 13 new): typing, deleting and moving at every cursor; IME
    mirroring; split and clipboard; occurrences; Cmd-click and Option-drag; minimap; regex replace and Replace All
    with undo; invalid and pathological patterns; Replace All above the threshold as one undo step; Select All
    Matches; palette line, command, heading and tab modes.

## Exit criterion status

| PLAN Phase 4 item | Status |
|---|---|
| Replace all with 1M matches in the 1 GB fixture completes as one undo step within the memory budget | **PASS.** 1,283,965 matches in 482 ms, one undo step; undo takes 3.8 ms and restores a clean document. Footprint 65.5 MB settled before, 72.1 MB peak while it runs, 65.7 MB settled after. All under the 80 MB "1 GB file open" budget. |
| 1,000 cursors type within the keystroke budget | **PASS.** 1,000 cursors in the 1 GB log, 100 keystrokes, each with a frame: p99 3.67 ms, max 3.85 ms (budget < 8 ms). |
| A pathological pattern is stopped by the limit, UI stays responsive | **PASS.** `^(\S+\s?)*\d{20}$` over 1 GB: "Pattern too expensive" after 47 ms. The longest main-thread gap while it ran was 6.3 ms (5 ms timer). App test: same check on a small file. |
| Minimap on: scroll budget holds in the 1 GB fixture and footprint grows < 5 MB | **PASS** (offscreen, see setup). 600 frames: CPU p99 3.65 ms, max 4.36 ms, 0 over 8.3 ms. Footprint 65.6 → 67.4 MB (+1.8 MB). |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (103 EditorCore, 19 SessionCore, 62 app). |

## Measurements vs budgets

Setup:

- MacBook Air M3 (Mac15,13), 16 GB, macOS 26.7.3, Release build, sandboxed, `scripts/measure.sh`
  (`build/measure-gate3-1.jsonl`, `build/measure-gate3-2.jsonl`; gate re-measurement after the memory fix below).
- **Screen locked**, so rendering is offscreen and frame times are GPU completion, as in earlier phases.
- The table uses one run, the second of two; the first gave similar numbers (Replace All peak 72.4 MB, after
  65.7 MB; minimap +1.7 MB). The jsonl files were then overwritten by two runs on the committed build, which agree:
  Replace All 65.3/65.5 MB before, 71.8/72.3 MB peak, 65.3/65.5 MB after; minimap +1.8 MB; 1,000-cursor p99
  3.91/3.11 ms; pathological pattern stopped in 45 ms with a 6.3 ms longest gap.
- Steps run in this order on the 1 GB log after the regular file measurements: 1,000 cursors, literal count, regex
  count, pathological pattern, a 3 s settle, Replace All and its undo, then the minimap scroll.

| Metric (1 GB log, 8 cores) | Budget | Measured |
|---|---|---|
| 1,000-cursor keystroke to frame, p99 | < 8 ms | 3.67 ms (p50 0.77, max 3.85) |
| Literal "ERROR", all matches (parallel `count`) | < 1.5 s | 26.3 ms (1,283,965). The Phase 3 single-threaded bench path is still in the file event: 182 ms. |
| Regex `status=5\d\d ms=\d{3}`, all matches (JIT, parallel) | < 2 s | 61.6 ms (1,392,049) |
| Regex next match from the middle | < 50 ms (literal budget) | 0.005 ms |
| Pathological pattern stopped | UI responsive | 47 ms; longest main-thread gap 6.3 ms |
| Replace All "ERROR" → "FAULT", 1.28M matches | one undo step | 482 ms, 1 step, undo 3.8 ms |
| Footprint during Replace All | 80 MB (1 GB file open) | 65.5 settled before, 72.1 peak, 65.7 settled after |
| Scroll with minimap, CPU per frame | < 2 ms mean, none > 8.3 ms | mean 1.49, p99 3.65, max 4.36, 0 over |
| Scroll without minimap, same file and run | same | mean 1.23, p99 2.83, max 4.03, 0 over (from the regular file measurements) |
| Minimap extra footprint | < 5 MB | +1.8 MB |

EditorCore perf tests (Release, 256 MB in memory, `scripts/test.sh --perf`):

- 1,000 cursors × 100 keystrokes: 10 ms in total.
- Regex parallel count: about 3 ms.
- Literal parallel count: 5.7 ms, against 9 ms single-threaded.
- Streamed Replace All with 3.3M matches: about 1.4 s; average Memory Physical delta about 0 MB.

### Memory after Replace All (fixed at the gate)

The first measurement had Replace All at 72.2 MB settled before, 96.6 MB peak and 96.3 MB settled after, over the
80 MB budget. `vmmap` showed the extra as free memory in malloc's small regions (about 50 MB of fragmentation with
14 MB live), which `malloc_zone_pressure_relief` did not return. A C reproduction confirmed that megabyte buffers
allocated on several threads and freed on another stay dirty after the free. A scratch harness on the 1 GB log
showed the retained memory grew with the worker count (about 4 MB per worker). Changes:

- `PageBuffer` (EditorCore `Bytes.swift`): buffers from 256 KB up are `mmap`ed and `munmap`ed. It is used for the
  rewrite's chunk output and the literal engine's window buffer.
- Replace All counts first and collects piece edits only when there are at most 100k matches. It no longer collects
  100k edits and then drops them, which had left about 11 MB.
- Stream chunks are 512 KB with at most one per worker in flight (were 1 MB, two per worker). This halves the
  transient peak (+7 MB instead of +14 MB) for about 5% more time.

Cost: fresh mapped pages are zero-filled on every chunk, so the parallel literal count is a little slower (26 ms vs
17-19 ms on 1 GB, 5.7 vs 3.4 ms in the perf test). That is still far inside the budget.

## Deviations from PLAN

- **Secondary carets do not blink.** They are quads in the Metal frame, and blinking them would cost a frame per
  blink, which PLAN 3.4 rules out. The primary caret blinks as before.
- **Vertical moves with several cursors** use code point columns, not pixel x. Each cursor keeps its own column.
- **Minimap setting:** there is no Settings window yet (Phase 9), so it is only in the View menu and the palette.
- **Session restore** keeps only the primary selection. Secondary cursors are not persisted (PLAN 5 lists "cursors";
  the manifest format is unchanged).
- **Regex match length:** matches are bounded by the 16 MB maximum window. A longer match is cut at the window
  edge.
- **Highlighting:** a regex match that starts in an earlier, unshaped segment of a long line is not highlighted.
  Navigation and counting still find it. Highlighting returns nothing when more than 50k matches are visible or the
  limits are hit.
- **Showing Find while the bar is open** no longer replaces the pattern with the selection, which is usually the
  current match. Use Selection for Find (⌘E) still does.
- **Palette commands** come from the live main menu rather than a static table. This keeps titles, shortcuts and
  enabled state in step with the menus.

## Deferred

- The literal engine copies every window into a buffer, even when the range is contiguous in the mapping (an
  unedited file). Scanning the mapping in place would avoid the copy and the page faults.
- The regex engine's `Context.scratch` is a malloc'd array of 4 MB or more per chunk, used only when a window spans
  non-adjacent pieces (an edited document). It could leave memory in malloc after a parallel regex count or Replace
  All on a heavily edited document. Not measured.
- Move the Phase 3 `search` bench (the `searchAllMs` field) to `TextSearch`'s parallel count. Today the file event
  still times the old single-threaded path.
- Persist secondary cursors in the session manifest.
- Minimap toggle in Settings (Phase 9).
- The Replace All output file stays in the buffers directory while the undo stack references it. It is cleaned up
  with the tab's other owned files.

## Manual checks (not done; need a person)

- Japanese IME (Kotoeri) composition with several cursors: marked text at the primary cursor and the commit
  mirrored to all of them.
- Emoji & Symbols picker inserting at every cursor.
- VoiceOver with several cursors, the find/replace bar and the command palette.
- Visual check of the minimap on screen (colors in light and dark, box and marks). Measurements ran offscreen
  because the screen was locked.
- Real-display scrolling with the minimap on, at 120 Hz present timing.
- Clean-machine install and notarization (no Developer ID; signing is ad hoc).
