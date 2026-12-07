# CleanerEdit — Plan

A super lean, very fast plain-text and Markdown editor for macOS. Sublime Text's core strengths, nothing else.

This is the original design. All phases are implemented; measured results are in [docs/perf-results.md](docs/perf-results.md) and [docs/phases/](docs/phases/).

Decided: native Swift, macOS 26+, App Sandbox from day one. No Tauri, no Windows, no Rust core. Distributed directly (Developer ID, notarized, Sparkle updates) for now; the sandbox keeps a later Mac App Store build possible. Open source.

---

## 1. Why native Swift

| Concern | Native Swift (chosen) | Tauri 2 / webview | Rust GPU UI (GPUI) |
|---|---|---|---|
| GB files | Works with our own buffer and view | CodeMirror/Monaco keep the document in the JS heap; GB needs a custom viewport fed over IPC | Works with our own buffer |
| Latency | In-process, synchronous | IPC plus webview compositor per keystroke and scroll frame | Excellent |
| Cold start, memory | Best: system frameworks only | Webview processes: slower start, roughly 100 MB+ baseline | Good |
| Native feel, IME, accessibility | Native chrome; system text input and VoiceOver APIs available (hand-wired in a custom view) | Web feel | Non-native chrome; weak accessibility |
| Sandbox / App Store | First-class | Possible, more friction | Possible |
| Windows | No | Yes | Yes |

The large-file requirement forces a custom editor view in every stack. Given that, native gives the best speed, footprint and feel, and direct Metal access for GPU text rendering, and Windows is not a goal.

**Why no Rust core:** everything the core needs is reachable from Swift directly: mmap and `clonefile` from Darwin, tree-sitter and PCRE2 and cmark-gfm as C libraries. A second language and an FFI layer would buy nothing inside a Mac-only app.

---

## 2. Scope

**In v1:** multiple windows, each with tabs and an optional folder, large files with full editing, hot exit, multiple cursors, regex find/replace (PCRE2 with JIT), command palette, go-to-line, open folder with sidebar, quick-open and find in files, minimap (setting), syntax highlighting (22 languages), Markdown aids and optional live preview, light/dark, encoding and line-ending handling, sandboxed, Sparkle updates.

**Out of scope for v1:**

| Excluded | Note |
|---|---|
| Plugins, extension API, scripting | Also incompatible with a lean sandboxed app |
| LSP, autocomplete, diagnostics | |
| Git integration, diff view | |
| Terminal, build systems, command-line launcher tool | `open -a CleanerEdit file` works |
| Split panes, code folding | |
| Snippets, macros, Vim/Emacs modes | |
| Custom themes and keymap files | Two built-in themes; system key bindings respected |
| Persistent undo across restarts | Text and cursors survive, undo stack does not |
| iCloud sync, collaboration | |
| Markdown math, diagrams, PDF export | |

---

## 3. Architecture

```
App target (AppKit, Swift 6)                 EditorCore (local Swift package, no AppKit)
----------------------------                 -------------------------------------------
Window, tab bar, menus, status bar           PieceTree over mmap, snapshots, undo
EditorView (custom NSView, Metal)            LineIndex (lazy, background)
Find bar, command palette                    Selections, edit transactions
Preview pane (WKWebView, lazy)               Search/replace (PCRE2 + JIT, memmem)
Folder sidebar, quick-open, find-in-files UI Highlighter (tree-sitter C API)
SessionController, bookmarks, Sparkle        Encoding, line endings, SessionStore
                                             FolderIndex, FindInFiles
C targets (vendored, static): tree-sitter + grammars, PCRE2, cmark-gfm
```

- `EditorCore` has no UI dependency, so it is unit-tested and benchmarked with `swift test` alone.
- Concurrency: a document is main-actor state. Background work (indexing, search, parsing, autosave) receives an immutable `Sendable` snapshot and posts results back.

### 3.1 Is TextKit 2 enough? No.

| | TextKit 2 / NSTextView | Custom view (chosen) |
|---|---|---|
| Storage | Whole document in `NSTextStorage` (UTF-16 attributed string, about 2x file size for ASCII, loaded up front) | mmap; nothing loaded but what is shown |
| Layout unit | Paragraph. A 100 MB single line is one layout job | Line segments; only visible columns are shaped |
| Scrolling big documents | Heights are estimated; scroller jumps and drifts | Scroll position is a byte anchor, exact |
| Highlighting | Attributes on storage or rendering attributes; costly at scale | Colors applied to visible lines at draw time |
| Multiple cursors | Multiple selections supported for display, editing is manual | Built into the model |
| IME, accessibility, key bindings | Free | Hand-wired (3.5, 3.6) |

A hybrid (NSTextView for small files, custom view for large) was considered and rejected: two editors means every feature is built and tested twice and behaves differently by file size. One custom view for all files. TextKit stays in use only for ordinary fields (find bar, palette).

### 3.2 Text buffer (Swift)

- **Piece tree:** persistent B-tree whose leaves hold pieces `(source, byteOffset, byteLength, newlineCount)`. `source` is either the original file or the add buffer. Internal nodes cache byte and newline totals, so offset and line lookups are O(log n).
- **Immutability:** nodes are `final class` and never mutated after publication; an edit copies the path from leaf to root. A snapshot is a root reference. This gives lock-free background work and cheap undo (a stack of roots plus selections, grouped into transactions).
- **Original file:** `mmap` read-only, accessed as `UnsafeRawBufferPointer` (or `RawSpan`). Files under 8 MB are read into memory instead.
- **Stable snapshot by APFS clone:** on opening a large file, clone it into the app container (`clonefile`; instant, no extra space) and map the clone. Benefits: no crash if another process truncates the original, and hot exit has a fixed base to journal against. Fallback when cloning fails (other volume, network share): map the file directly, record size, mtime and sampled block hashes, and watch it.
- **Add buffer:** in memory for small documents; an append-only file in the container for large ones, which makes persistence nearly free.
- **Hot-path rules:** no `String` or `Character` in buffer, index, search or layout feeding code; bytes only. `String` is created for visible lines alone. Watch ARC traffic in tree traversal (benchmarks in Phase 0).
- **Save (sandbox-safe atomic):** stream pieces to a file in the directory returned by `FileManager.url(for: .itemReplacementDirectory, appropriateFor: fileURL)`, fsync, then `replaceItemAt`. A temp file next to the target is not allowed in the sandbox. Afterwards re-clone and reset to one piece.
- **External changes:** `NSFilePresenter` (works in the sandbox) reports changes, moves and deletions of open files.

### 3.3 Line index

- Background scan with `memchr`, storing newline counts per 64 KB chunk (1 GB gives about 16k entries).
- The document is usable before the scan ends: viewport anchored by byte offset, scroller by byte fraction, line numbers filling in as the scan passes them.
- Edits update counts through the piece tree; no rescans.

### 3.4 Rendering and viewport

- One layer-backed custom `NSView` per editor, without `NSScrollView`: the view owns scrolling, because document height in points is unknown and too large for a real document view. An `NSScroller` is driven manually.
- **GPU rendering with Metal (primary).** The view hosts a `CAMetalLayer`. Core Text does only shaping (`CTLine` → glyph IDs, positions, fallback fonts); each glyph is rasterized once with Core Graphics into a grayscale (R8) atlas texture, color emoji into a small RGBA atlas. A frame is one instanced draw of textured quads (glyphs) plus solid quads (selections, match highlights, current line, cursors, gutter). Why over per-line Core Text layers:
  - **RAM:** a 2048² R8 atlas is 4 MB and covers every glyph on screen; per-line layer backing stores on a Retina 5K window cost tens of MB and grow with window size.
  - **Speed:** a full-screen frame is a few thousand quads, well under 1 ms of GPU time, so scrolling and edits never wait on CPU rasterization. CPU work per frame is shaping only newly visible lines.
  - **Fidelity is not lost:** macOS has drawn text with grayscale antialiasing since 10.14, which the atlas reproduces; Core Text still picks fonts and fallbacks.
- **Draw on demand, not continuously.** No frames when idle. A display link (`NSView.displayLink`) runs only while scrolling or animating, at the screen's rate (120 Hz on ProMotion); otherwise a frame is encoded only after an edit, selection change or resize. Cursor blink toggles one tiny overlay, not a frame of text.
- **Bounded caches:** shaped-line cache is LRU by count (visible lines plus a margin), atlas evicts least-recently-used glyphs when full. Both cleared on memory pressure (3.12).
- Core Graphics path kept only for printing and for a software fallback if Metal is unavailable (not expected on macOS 26 hardware).
- **Scroll position:** (byte offset of top line, pixel offset within it). Scroller thumb from the line index when ready, byte fraction before.
- **Long lines:** lines over 16 KB are cut into segments at grapheme boundaries. No wrap: only segments under the visible columns are shaped. Wrap: `CTTypesetter` line breaking per segment, heights estimated for unseen segments. Shaping and bidi are per segment in such lines (accepted limitation).
- Soft wrap default: on for Markdown, off otherwise.
- **Minimap (setting, default off):** Sublime-style overview strip on the right edge, toggled in Settings and the View menu.
  - Drawn in the same Metal pass: each run of non-whitespace becomes one tiny solid quad (about 1–2 px per character, 2 px per line), colored from syntax highlighting when available, else the text color. No glyphs, no cached bitmap.
  - Shows a window of lines around the viewport (as many as fit in its height), scrolling proportionally like Sublime; for huge files it never covers the whole file, so cost stays constant.
  - Translucent box marks the visible region; click jumps, drag scrolls. Search matches and the cursor line are marked.
  - Quads are generated only from lines already in the line index and computed for visible minimap rows only; long lines are clipped to the minimap width without shaping.
- Selections, match highlights, marked text and current-line highlight are quads in the same Metal pass; the blinking cursor is a separate tiny layer so blinking costs no frame.
- Standard controls elsewhere, so macOS 26 appearance (glass toolbar, materials) comes from the system; the custom tab bar uses the system glass/material views.

### 3.5 Text input and IME

- `keyDown` goes to `inputContext.handleEvent`; the view implements `NSTextInputClient` (`insertText`, `setMarkedText`, `unmarkText`, `selectedRange`, `markedRange`, `attributedSubstring(forProposedRange:)`, `firstRect(forCharacterRange:)`, `characterIndex(for:)`). This covers IME composition, dictation, emoji picker, press-and-hold accents and reconversion.
- Commands arrive through `doCommand(by:)`, so the standard key-binding system (including the user's `DefaultKeyBinding.dict`) works; each selector maps to a core command.
- **Range mapping:** the protocol speaks document-wide UTF-16 ranges, the core speaks UTF-8 bytes. The view exposes a sliding window of text around the primary cursor as "the document" and translates within it. Avoids a UTF-16 index over GB files.
- Multiple cursors: composition happens at the primary cursor and is mirrored to the others on commit.
- Also hand-built: drag and drop of text and files, Services menu, Look Up, spelling off by default (optional for Markdown later), undo naming.

### 3.6 Accessibility

- The view adopts the `NSAccessibility` text-area role: value, selected text and range, insertion-point line, `string(for:)`, `line(for:)`, `range(forLine:)`, `frame(for:)`, visible range, and posts value/selection change notifications.
- Same sliding-window mapping as IME. Whether VoiceOver is comfortable with a window instead of the whole document is checked in Phase 0.
- Honors Increase Contrast, Reduce Motion, Reduce Transparency, and full keyboard access for tab bar and palette.

### 3.7 Syntax highlighting

- tree-sitter through its C API, vendored as a SwiftPM C target; grammars are C sources compiled in and initialized on first use.
- `TSInput` read callback reads straight from piece-tree leaves, so the parser never needs a contiguous copy. Each edit sends `ts_tree_edit` and reparses incrementally on a background task; the view paints with the old tree and repaints when the new one lands.
- Highlight queries run for the visible byte range only.
- Thresholds: on up to 20 MB, off above. Lines over 10 KB are not highlighted.
- Languages (22): Markdown, JSON, YAML, TOML, HTML, XML, CSS, JavaScript, TypeScript, Python, Rust, Swift, Go, C, C++, C#, Java, Kotlin, PHP, Ruby, Shell, SQL. Detection by extension, then shebang. Each grammar adds roughly 0.2–1 MB; bundle budget re-checked in Phase 6.

### 3.8 Search and replace

- **Literal:** Darwin `memmem`/`memchr` over mapped bytes (case-insensitive ASCII via a small custom scanner).
- **Regex:** PCRE2 (vendored C, about 0.5 MB), matching UTF-8 bytes directly. Full Sublime-style syntax including backreferences and lookaround. Match and depth limits bound runaway patterns; hitting a limit reports "pattern too expensive" instead of hanging. JIT on: PCRE2 is built with JIT support and the app carries `com.apple.security.cs.allow-jit` (hardened runtime). Interpreter fallback if JIT compilation fails.
- Swift `Regex` and `NSRegularExpression` are not used: both need `String`/UTF-16 text, not raw mapped bytes.
- Unedited large file is one contiguous slice: split at newlines and search chunks in parallel. Edited buffers: search line by line across pieces, copying only lines that straddle a piece boundary. Multi-line patterns on huge files fall back to sequential windowed matching.
- Search from the cursor first so the next match is immediate, then the rest in the background. Results stream in, the count shows "N+" until done, every search is cancelable.
- Match highlights are computed for visible lines only.
- **Replace all:** under 100k matches, one transaction of piece edits. Above, stream the result to a new backing file in the container and reset the tree. One undo step either way.

### 3.9 Encoding and line endings

- Internally bytes read as UTF-8. Invalid sequences show a replacement character but keep their bytes, so untouched regions round-trip exactly.
- Detection: BOM, then UTF-8 validation of the first 1 MB (rest in background), then `NSString.stringEncoding(for:encodingOptions:convertedString:usedLossyConversion:)` on a sample, Windows-1252 as last resort.
- Non-UTF-8 files are transcoded on open into a container file (streamed, with progress) and back on save. Status bar shows the encoding; reopen/save with encoding are commands.
- Line endings: detected from the first 1 MB, preserved as-is (including mixed), new lines use the majority style, conversion is an explicit command.
- NUL bytes in the first block: open read-only with a notice.

### 3.10 Shell

- AppKit, no storyboard, no SwiftUI on the launch path (SwiftUI acceptable for Settings).
- No `NSDocument`: its autosave and reading model assume whole-file loads. A small own document model, plus `NSDocumentController.noteNewRecentDocumentURL` for the Open Recent menu.
- Multiple windows (3.13), each with a minimal custom tab bar (dirty dot, close, reorder, overflow). Only the active tab's buffer is opened at launch; others load on first activation.
- Command palette: static command table, small fuzzy matcher. `:123` goes to a line, `#` lists Markdown headings, plain text filters commands and tabs.
- Status bar: line/column, selection count, encoding, line endings, syntax, large-file indicator.

### 3.11 Open folder, sidebar, find in files

- **Open folder** through `NSOpenPanel`; the sandbox then grants the whole tree, kept across relaunch with a security-scoped bookmark. One folder per window in v1, restored with the session.
- **Sidebar:** collapsible file tree (`NSOutlineView`, lazily expanded), hidden by default when only files are open. New file, rename, move to Trash, reveal in Finder. No git status.
- **FolderIndex:** background walk with `getattrlistbulk`/`FileManager` enumeration, skipping hidden folders, binary files and excludes from `.gitignore` plus a user exclude list. Kept current with FSEvents (works for granted folders). Feeds quick-open.
- **Quick-open** (Cmd-P): fuzzy file-name match over the index, merged into the command palette.
- **Find in files:** literal (`memmem`) or PCRE2 across files in parallel, each file mapped read-only; files already open are searched from their buffers so unsaved edits count. Results stream into a results tab grouped by file, cancelable. Replace in files writes through the open-buffer path (one undo step per file, files opened as dirty tabs) rather than editing on disk behind the user's back.
- Large files are searched like any other; files over the large-file threshold are skipped by an option, off by default.
- Markdown preview images resolve without a prompt when the document lives in the open folder.

### 3.12 Speed and memory discipline

Speed and low RAM are the top requirements; every feature has to fit the budget table (section 7), and a missed budget blocks the release.

**Memory**
- Mapped file pages are clean and reclaimable by the OS; they don't count toward footprint. Nothing copies a file into RAM except files under 8 MB.
- Restored tabs stay unloaded until first activated. Tabs inactive for 30 s drop their shaped lines, highlight data and tree-sitter tree (reparsed on activation; cheap under the 20 MB highlight limit). The buffer itself (piece tree + mapping) stays, it is tiny.
- Large add buffers and undo data are file-backed in the container; undo uses structural sharing, never full copies.
- Folder index and find results are compact: paths in one byte arena with offsets (no per-file `String`/`URL` objects), results as byte offsets with previews built only for visible rows.
- The Markdown preview's `WKWebView` (a separate process, tens of MB) is created on demand and torn down when the preview is closed.
- A memory-pressure source (`DispatchSource.makeMemoryPressureSource`) drops all caches: shaped lines, glyph atlas, highlight trees of inactive tabs, folder previews.
- No SwiftUI or Combine on editor paths; no Foundation bridging in `EditorCore`.

**CPU**
- The main thread never does file I/O or work proportional to file size.
- Hot loops use SIMD: libc `memchr`/`memmem` (already NEON-vectorized), `SIMD16<UInt8>` newline counting and UTF-8 validation.
- Line indexing, search and find in files run in parallel on bounded task groups; visible-range work at `.userInitiated`, the rest at `.utility`.
- Idle means idle: no timers, no frames, no polling (FSEvents and file presenters push changes).

**GPU**
- The GPU draws text and UI (3.4). Search and indexing stay on the CPU: they are memory-bandwidth bound, and NEON already saturates bandwidth on unified memory, so a compute-shader path would add complexity without speedup.

**Startup**
- No nibs or storyboards, static C libraries, grammars initialized on first use, Sparkle loaded after the first frame, the session manifest read before anything else.

### 3.13 Windows

- File > New Window (Cmd-Shift-N). Open file/folder goes to the current window; Open in New Window (Option-Cmd-O, and Option held in the open panel or on Finder drops) opens a new one. Opening a folder in a window that already has one asks: replace or new window.
- Each window owns its tab bar, its optional folder (sidebar, quick-open and find-in-files scope) and its own find state. Opening a file that is already open in another window focuses that tab instead of duplicating the buffer.
- Tabs drag between windows and out to a new window; the buffer moves as-is (unsaved content, undo, selections, scroll).
- Window menu lists windows; standard Cmd-` cycling and full-screen work.
- Session manifest stores every window (frame, screen, full-screen state, folder bookmark, tabs, active tab); restore recreates them all, with only each window's active tab loaded.
- RAM: the Metal device, pipeline state, glyph atlases, fonts and shaped-line caches are shared by all windows. Per-window cost is the drawable and a small amount of state; drawables are released for minimized or fully occluded windows (`NSWindow.occlusionState`) and recreated on show.

---

## 4. App Sandbox and distribution

### Entitlements (v1, direct distribution)

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | Kept so an App Store build stays possible and the app stays contained |
| `com.apple.security.files.user-selected.read-write` | Files and folders from open/save panels, drag and drop, Finder "Open With" |
| `com.apple.security.files.bookmarks.app-scope` | Reopen those files and folders after relaunch |
| `com.apple.security.cs.allow-jit` | PCRE2 JIT (hardened runtime) |
| `com.apple.security.network.client` | Sparkle appcast and update download; also covers the WKWebView preview if it needs it (Phase 0). Page code never loads remote content |
| Sparkle mach-lookup temporary exceptions (`$(PRODUCT_BUNDLE_IDENTIFIER)-spks`, `-spki`) | Sparkle 2's sandboxed installer XPC service, as its docs require |

No helper tools beyond Sparkle's bundled XPC services. Hardened runtime on.

**A later App Store build** drops Sparkle (and with it the mach-lookup exceptions and likely `network.client`), keeps everything else. One `#if` / build configuration separates the two.

### File access

- Every file the user opens gets a security-scoped bookmark (`.withSecurityScope`) stored in the session manifest and in recents.
- On restore: resolve the bookmark, `startAccessingSecurityScopedResource`, refresh it if stale, and balance with `stop…` when the tab closes. Inactive tabs resolve lazily on activation.
- Bookmarks follow renames and moves. If one fails to resolve, the tab shows "file unavailable — locate…" and keeps any unsaved content.
- For a single opened file the sandbox grants the file only, never its folder. Consequences: atomic save uses the item-replacement directory (3.2); Markdown preview cannot read sibling images unless the file is inside an opened folder (3.11) or the user grants the folder once.
- Untitled buffers are saved through `NSSavePanel`, which grants access to the chosen location.

### Storage

- All session data lives in the container, located via `FileManager` (`.applicationSupportDirectory`), never a hardcoded path.
- Clones of large originals go into the container. Cloning a user-selected file into the container should be permitted and same-volume in the common case; verified in Phase 0.

### Distribution checklist

- **Direct (v1):** Developer ID signing, notarization and stapling, DMG. Sparkle 2 with EdDSA-signed appcast attached to each GitHub release (feed: `releases/latest/download/appcast.xml`); update check opt-in prompt on second launch.
- `CFBundleDocumentTypes`: editor for `public.text` and common source types; alternate rank for `public.data` so any file can be opened without hijacking defaults.
- Privacy manifest (`PrivacyInfo.xcprivacy`) declaring required-reason APIs actually used (file timestamps, `UserDefaults`, disk space). No tracking, no data collection; the only network traffic is the Sparkle update check.
- No private APIs, no downloaded code. Keeps the App Store path open.
- **Open source:** public repository, license proposed MIT (compatible with tree-sitter MIT, PCRE2 BSD, cmark-gfm BSD-2, Sparkle MIT); attributions in an Acknowledgements pane.

---

## 5. Session persistence (hot exit)

### Stored

- **Manifest:** window frames, tabs in order, active tab; per tab: buffer id, bookmark, display path, encoding, line endings, syntax, selections, scroll anchor, wrap, dirty flag, fingerprint of the on-disk file (size, mtime, sampled hashes).
- **Content** only for untitled or dirty buffers. Clean files reopen from disk through their bookmark.

### Layout (inside the container's Application Support)

```
CleanerEdit/
  session.plist           manifest (binary plist, schema version, checksum)
  session.plist.bak       previous generation
  buffers/<id>.txt        full snapshot of a small dirty/untitled buffer (plain UTF-8, rescuable by hand)
  buffers/<id>.orig       APFS clone of a large original
  buffers/<id>.add        append-only add buffer of a large document
  buffers/<id>.pieces     piece-list snapshot (compact binary, checksummed)
```

### Two tiers

| | Small (up to 8 MB) | Large |
|---|---|---|
| Stored | Full text snapshot | Clone + add buffer + piece list |
| Autosave cost | Rewrite the file | Append new bytes, rewrite piece list (KBs) |
| Restore | Read file | Map clone and add buffer, load piece list |

A large untitled buffer (say a 500 MB paste) is the large tier with an empty original.

### When

- Debounced: 1 s after the last edit, at least every 10 s during continuous typing.
- Also on tab switch, app deactivation, sleep, and quit (synchronous flush; quit never asks to save).
- Cursor, scroll and tab-order changes ride the same debounce.
- Writes run off the main thread from an immutable snapshot.

### Crash safety

- Each file: write to a temp name, fsync, rename. Manifest last, so it never references content not on disk.
- Bad or missing manifest falls back to `.bak`.
- A piece list records the add-buffer length it is valid for; trailing bytes after a crash are ignored.
- Buffer files not referenced by the manifest move to `buffers/orphaned/` for 7 days and are offered through a "Recover…" command.
- Worst case after a hard kill or power loss: the last debounce interval of typing.

### Conflicts on restore

- Dirty buffer, file changed on disk: restore the unsaved version, flag the tab, offer keep mine / reload / open both.
- File missing or bookmark dead: content restored as a dirty buffer that remembers its old path.
- Clean buffer, file changed: reload silently.

---

## 6. Markdown

### Editing aids (small, fixed set)

- tree-sitter Markdown highlighting; headings bold, code spans and markup characters dimmed.
- Return continues lists, task lists and quotes; Return on an empty item ends the list. Tab/Shift-Tab indent items. Ordered lists renumber.
- Toggle bold, italic, inline code, link (pasting a URL over a selection makes a link). Heading level up/down. Toggle checkbox.
- Go to heading from the palette.

### Preview

- Side pane with `WKWebView`, created only on first toggle. System framework: no binary cost, no startup cost when unused.
- Markdown to HTML with cmark-gfm (C; CommonMark plus tables, task lists, strikethrough, autolinks). Its source-position output tags each block with source lines, used for two-way scroll sync and for swapping only changed blocks.
- Updates debounced at 100 ms. One bundled stylesheet, light and dark.
- Page JavaScript disabled, remote loads blocked by a content rule list. Local images resolve inside an opened folder, otherwise after a one-time folder grant (section 4).
- Unavailable above 5 MB.
- The app carries `network.client` anyway (Sparkle), so a sandboxed `WKWebView` needing it is no longer a blocker. Phase 0 only confirms remote loads are really blocked.

---

## 7. Performance budgets

Reference machine: base Apple silicon MacBook Air, release build, sandboxed, warm disk cache unless noted.

| Metric | Budget |
|---|---|
| Cold start to first frame, empty session | < 180 ms (was 120 ms; an empty AppKit app takes ~157 ms on the test Mac) |
| Cold start to first frame, 30 restored tabs (one active) | < 200 ms |
| Open 1 GB file to first painted screen | < 100 ms |
| 1 GB file: line index complete | < 1 s |
| Jump to end or to a line in a 1 GB file (index ready) | < 16 ms |
| Scrolling, any file | No frame over 8.3 ms (120 Hz) |
| Keystroke to frame commit, p99, any file size | < 8 ms app time |
| Literal search, 1 GB, next match near cursor | < 50 ms |
| Literal search, 1 GB, all matches | < 1.5 s |
| Regex search, 1 GB, typical pattern, all matches (JIT) | < 2 s |
| Open folder of 100k files: tree shown | < 100 ms (top level) |
| Folder index of 100k files complete | < 2 s |
| Find in files, literal, 1 GB across 50k files | < 2 s |
| Memory, empty window | < 35 MB footprint |
| Memory, 1 GB file open, unedited | < 80 MB footprint (mapped file pages excluded) |
| Memory, 30 restored tabs, one active | < 60 MB footprint |
| Memory, folder of 100k files indexed | < 20 MB above baseline |
| Minimap on | No change to scroll budget; < 5 MB extra |
| Idle (no input) | 0% CPU, no frames encoded |
| Scroll frame CPU time | < 2 ms (shaping new lines included) |
| Autosave | Never blocks the main thread > 1 ms |
| App bundle size (incl. 22 grammars, Sparkle) | < 20 MB |

### How to measure

- **Fixtures** from a generator script (not checked in): 1 GB log, 2 GB text, 500 MB single-line JSON, 100 MB minified JS, mixed-encoding samples.
- **Core:** benchmark target in the `EditorCore` package (load, index, random edits, search, replace).
- **App:** `os_signpost` around launch, open, key event to commit, scroll frames; inspected in Instruments. `XCTApplicationLaunchMetric`, `XCTOSSignpostMetric`, `XCTMemoryMetric` in a performance test target.
- **Memory:** `phys_footprint` via `task_info`; `footprint` and `vmmap` on the command line.
- **Soak test:** 8 hours of scripted editing, scrolling, tab switching and searching; footprint must stay flat (no growth beyond caches).
- **Gate:** the suite runs on one fixed machine before each release; a missed budget blocks the release.

---

## 8. Milestones

| Phase | Content | Exit criterion |
|---|---|---|
| **0. Spikes** | Throwaway sandboxed prototype: Swift piece tree over mmap, Metal glyph-atlas viewport view with Core Text shaping and segmentation, `NSTextInputClient`, clone into container, bookmark round trip (file and folder), PCRE2 JIT under hardened runtime + sandbox, sandboxed Sparkle 2 update from a test appcast. | 1 GB file and 500 MB single-line file paint in < 100 ms and scroll with no frame over 8.3 ms (signpost trace). Japanese IME and emoji picker work. VoiceOver reads and navigates lines. Clone, bookmark restore, JIT and a Sparkle update all work in a notarized sandboxed build. Footprint with both files open within the memory budgets. Each item recorded as pass/fail before Phase 1. |
| **1. MVP editor** | Sandboxed app: open, edit, save (atomic), tabs, undo/redo, selection, clipboard, literal find, encodings, line endings, status bar, light/dark. | Round-trip test: every corpus file (UTF-8, UTF-16, Latin-1, CRLF, mixed, invalid bytes) opens and saves byte-identical. Used as daily editor for a week. |
| **2. Hot exit** | Manifest, bookmarks, small-tier snapshots, debounced autosave, restore, conflict handling, orphan recovery. | Automated: 20 tabs incl. untitled and dirty, `kill -9` at a random moment, relaunch. All tabs, text, cursors and scroll return, at most one debounce interval lost, saved files writable again without a panel. 100 runs, 0 failures. |
| **3. Large-file hardening** | Background line index, clone snapshots, large-tier journal, external-change handling, streaming save. | All large-file budgets pass on fixtures. Hot-exit test passes with a dirty 1 GB buffer. Truncating the original from another process does not crash the app. |
| **4. Power editing** | Multiple cursors, PCRE2 find/replace with parallel search, command palette, go-to-line, minimap setting. | Replace all with 1M matches in the 1 GB fixture completes as one undo step within the memory budget. 1,000 cursors type within the keystroke budget. A pathological pattern is stopped by the limit, UI stays responsive. Minimap on: scroll budget holds in the 1 GB fixture and footprint grows < 5 MB. |
| **5. Folders** | Open folder, sidebar, FolderIndex with FSEvents, quick-open, find/replace in files, folder in session. | Folder budgets pass on a 100k-file fixture. External create/rename/delete shows in the tree within 1 s. Find in files includes unsaved edits. Folder and its tabs return after `kill -9`. |
| **6. Syntax highlighting** | tree-sitter, 22 grammars, thresholds, theme colors. | Golden-file highlight tests pass per language. Keystroke budget holds in a 10 MB source file. Bundle < 20 MB. |
| **7. Markdown** | Editing aids, lazy preview, scroll sync, images via folder access. | cmark-gfm spec tests pass through our pipeline. Cold-start budget unchanged with preview off. Typing in a 1 MB Markdown file with preview on stays within the keystroke budget. Remote image in a document is not fetched. |
| **8. Windows** | Multiple windows per 3.13: new window, open files/folders in a new or current window, drag tabs between windows and out to new ones, per-window folder and sidebar, Window menu, session restores all windows. | `kill -9` harness with 3 windows (each with a folder and dirty/untitled tabs) restores everything. Moving a dirty tab between windows keeps its content and undo. Each extra empty window adds < 15 MB footprint. |
| **9. Release** | Full VoiceOver pass, Settings, document types, privacy manifest, acknowledgements, Sparkle appcast pipeline, public repo, release perf gate. | VoiceOver can read, navigate and edit. Notarized DMG installs on a clean macOS 26 machine and updates itself from version N to N+1 via Sparkle. Full budget table and 8-hour soak test pass. |

Order rationale: Phase 0 attacks what could invalidate the design (render speed, hand-built text input, sandbox assumptions). The buffer is large-file-capable from Phase 1; Phase 3 hardens rather than retrofits.

---

## 9. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Custom text view long tail (IME, accessibility, bidi, drag and drop, Services, Look Up) | Schedule; "almost native" feel | IME and VoiceOver spiked in Phase 0; system key bindings via `doCommand(by:)`; simplified bidi only in segmented huge lines. |
| Metal glyph-atlas renderer: emoji, ligatures, complex scripts and font fallback look off | Text quality | Core Text does all shaping and fallback; color glyphs in an RGBA atlas; visual comparison against `NSTextView` in Phase 0. |
| Memory creep over long sessions | RAM budget missed | Bounded LRU caches, inactive-tab cache drop, memory-pressure handler; 8-hour soak test with footprint sampling in the release gate. |
| Swift overhead in the buffer hot path (ARC, bounds and exclusivity checks) | Edit and search budgets missed | Bytes-only hot path, benchmarks from Phase 0, unsafe pointers in a few audited inner loops. |
| Sliding-window text mapping confuses an IME or VoiceOver | Input or accessibility bugs | Phase 0 check; fallback is a UTF-16 count carried in the piece tree for true document ranges. |
| Sandbox surprises (clone into container, preview without network entitlement, bookmark staleness, scoped-resource leaks) | Features blocked late | All spiked in Phase 0; start/stop access calls balanced and asserted in debug builds. |
| mmap without a clone (other volumes, network shares) | Crash or wrong content if the file changes | Fingerprint and file presenter; copy into the container below a size limit; warn above it. |
| Clones and journals pin disk space inside the container | Disk usage surprises | Drop clones of clean buffers on close; show session storage in Settings; warn past a cap. |
| PCRE2 JIT blocked or flaky under sandbox + hardened runtime | Regex budget missed | Phase 0 check; interpreter fallback, literal prefilter, parallel chunks. |
| Sparkle in a sandboxed app (XPC services, temporary exceptions, signing) | Broken updates in the field | Phase 0 end-to-end update test; release gate updates N to N+1 on a clean machine. |
| Find in files over huge trees | Slow or memory-hungry | Index excludes, streamed results, bounded concurrency, cancel on new query. |
| Hot-exit bug loses text | Trust | Crash-injection test from Phase 2 stays in the release gate; plain-text snapshots; orphans kept 7 days. |

---

## 10. Decisions (answered 2026-12-06)

| Question | Decision |
|---|---|
| Large-file editing | Full editing of multi-GB files (Phase 3 as planned) |
| Tabs and windows | Custom tab bar; multiple windows in v1 (added later, Phase 8) |
| Distribution | Direct only for now: notarized DMG + Sparkle 2. Sandbox kept so an App Store build stays possible |
| Regex JIT | On (`allow-jit` entitlement) |
| Languages | 22: the original 16 plus XML, C#, Java, Kotlin, PHP, Ruby |
| Preview if WebKit needs network | Add the network entitlement (already present for Sparkle) |
| Open folder | In v1: full sidebar, quick-open, find/replace in files (Phase 5) |
| Name and license | CleanerEdit, open source. License proposed MIT, to confirm |

Remaining open: confirm MIT.
