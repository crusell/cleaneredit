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
  - Up to 100k matches, the edits are collected in parallel and applied as one transaction of piece edits.
  - Above 100k matches, the replaced text is streamed in document order into `buffers/replace-XXXXXXXX.orig` (1 MB
    chunks, at most 2 per worker in flight). Newline counts are taken during the write. The file is fsynced and
    mapped, and the tree is reset to it with the old add buffer.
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
  - EditorCore, 101 tests in total. New suites:
    - `MultiCursorTests`
    - `RegexSearchTests`: reference comparison across window and chunk sizes, CR LF, invalid UTF-8, empty
      matches, lookbehind, limits, cancel
    - `ReplaceAllTests`: piece edits vs streamed rewrite, file output
    - `FuzzyTests`
    - `SingleReplaceTests`
  - Perf tests: 1,000 cursors, parallel regex/literal count, streamed Replace All.
  - App, 61 tests in total (`PowerEditingTests`, 12 new): typing, deleting and moving at every cursor; IME
    mirroring; split and clipboard; occurrences; Cmd-click and Option-drag; minimap; regex replace and Replace All
    with undo; invalid and pathological patterns; Replace All above the threshold as one undo step; Select All
    Matches; palette line, command, heading and tab modes.

## Exit criterion status

| PLAN Phase 4 item | Status |
|---|---|
| Replace all with 1M matches in the 1 GB fixture completes as one undo step within the memory budget | **Partly.** 1,283,965 matches in 454 ms, one undo step; undo takes 5.4 ms and restores a clean document. Footprint went from 72.2 MB (settled) to a 96.6 MB peak and stays at 96.3 MB after the replace and its undo. That is over the 80 MB "1 GB file open" figure, which is for an unedited file; PLAN has no separate budget for an edited one. Where the retained 24 MB comes from was not investigated (deferred). |
| 1,000 cursors type within the keystroke budget | **PASS.** 1,000 cursors in the 1 GB log, 100 keystrokes, each with a frame: p99 3.55 ms, max 4.90 ms (budget < 8 ms). |
| A pathological pattern is stopped by the limit, UI stays responsive | **PASS.** `^(\S+\s?)*\d{20}$` over 1 GB: "Pattern too expensive" after 45 ms. The longest main-thread gap while it ran was 6.0 ms (5 ms timer). App test: same check on a small file. |
| Minimap on: scroll budget holds in the 1 GB fixture and footprint grows < 5 MB | **PASS** (offscreen, see setup). 600 frames: CPU p99 3.67 ms, max 4.28 ms, 0 over 8.3 ms. Footprint 96.2 → 96.3 MB (+0.1 MB). |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (101 EditorCore, 19 SessionCore, 61 app). |

## Measurements vs budgets

Setup:

- MacBook Air M3 (Mac15,13), macOS 26.7.3, Release build, sandboxed, `scripts/measure.sh` (`build/measure-p4.jsonl`).
- **Screen locked**, so rendering is offscreen and frame times are GPU completion, as in earlier phases.
- The table uses one run, the second of two; the first gave similar numbers.
- Steps run in this order on the 1 GB log after the regular file measurements: 1,000 cursors, literal count, regex
  count, pathological pattern, a 3 s settle, Replace All and its undo, then the minimap scroll.

| Metric (1 GB log, 8 cores) | Budget | Measured |
|---|---|---|
| 1,000-cursor keystroke to frame, p99 | < 8 ms | 3.55 ms (p50 1.25, max 4.90) |
| Literal "ERROR", all matches (parallel `count`) | < 1.5 s | 17.3 ms (1,283,965). The Phase 3 single-threaded bench path is still in the file event: 191 ms. |
| Regex `status=5\d\d ms=\d{3}`, all matches (JIT, parallel) | < 2 s | 63.0 ms (1,392,049) |
| Regex next match from the middle | < 50 ms (literal budget) | 0.005 ms |
| Pathological pattern stopped | UI responsive | 45 ms; longest main-thread gap 6.0 ms |
| Replace All "ERROR" → "FAULT", 1.28M matches | one undo step | 454 ms, 1 step, undo 5.4 ms |
| Footprint during Replace All | (80 MB for 1 GB unedited) | 72.2 settled before, 96.6 peak, 96.3 settled after |
| Scroll with minimap, CPU per frame | < 2 ms mean, none > 8.3 ms | mean 1.48, p99 3.67, max 4.28, 0 over |
| Scroll without minimap, same file and run | same | mean 1.42, p99 3.75, max 4.21, 0 over (from the regular file measurements) |
| Minimap extra footprint | < 5 MB | +0.1 MB |

EditorCore perf tests (Release, 256 MB in memory, `scripts/test.sh --perf`):

- 1,000 cursors × 100 keystrokes: 12 ms in total.
- Regex parallel count: about 3 ms.
- Literal parallel count: 3.4 ms, against 9 ms single-threaded.
- Streamed Replace All with 3.3M matches: about 1.3 s; average Memory Physical delta about 6 MB.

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

- Investigate the 24 MB that stays after a streamed Replace All and its undo (96.3 MB vs 72.2 MB settled).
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
