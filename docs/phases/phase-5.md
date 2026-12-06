# Phase 5 — Folders

Branch `phase-5-folders`. PLAN section 8, Phase 5 (with 3.11 open folder, sidebar, find in files; 4 file access; 7
folder budgets).

## What was built

- **Open folder** (`FolderController.swift`, `AppDelegate.swift`, `MainWindowController+Folder.swift`):
  - File › Open Folder… (⇧⌘O). The Open panel (⌘O), Finder drops and Apple Events also accept directories.
  - Sandbox access comes from the panel or LaunchServices. A security-scoped bookmark is made on the folder queue
    and stored in the session.
  - One folder per window. Opening another one replaces it. Close Folder; the window stays open with no tabs when
    a folder is open.
  - The window title includes the folder name.
- **FolderIndex** (EditorCore `PathList.swift`, `FolderIndex.swift`, `Ignore.swift`):
  - `PathList`: relative paths in one sorted byte arena with 8-byte entries (offset, length, name start). Sorting
    by bytes keeps each directory's contents contiguous, so a directory's subtree is one range. Copy-on-write
    snapshots; insert, remove and subtree replace; compaction when garbage passes 64 KB and half the arena.
  - `FolderScanner` walks with `opendir`/`readdir` and `d_type` on the folder's serial utility queue. It skips
    hidden directories, `.DS_Store`, binary files by extension, gitignored paths and the user exclude list. Links
    to directories are not followed.
  - Gitignore: last match wins, negation, anchored and basename patterns, `**`, directory-only patterns, nested
    `.gitignore` files scoped to their directory. Rules are cached per directory during a walk or event batch.
  - User exclude list: gitignore syntax in UserDefaults `FolderExcludePatterns` (applies to the index and the
    sidebar).
- **FSEvents**: one stream per folder with file-level events, NoDefer, WatchRoot and 0.1 s latency, on the folder
  queue.
  - Only creations, removals and renames are applied. Content and metadata events (including the access time a
    read updates) are dropped, so find in files does not flood the index with its own reads.
  - A created or renamed directory is rescanned. A changed `.gitignore`, MustScanSubDirs or RootChanged rebuilds the
    whole index.
  - Changed directories are listed again in the sidebar.
- **Sidebar** (`SidebarView.swift`): a lazy source-list `NSOutlineView`.
  - A directory is listed off the main thread the first time it is expanded. Listings are relisted on events.
    Nodes are kept by name and kind, so expansion survives a refresh.
  - Directories first, then Finder order. Gitignored files are shown (they are only left out of the index).
  - Click or Return opens a file. Context menu: Open, New File…, Rename…, Move to Trash, Reveal in Finder.
  - Show Sidebar (⌃⌘S) and a draggable divider. Width and hidden state are in the session.
- **File operations** (`MainWindowController+Folder.swift`): New File in Folder… (⌥⌘N), Rename, Move to Trash and
  Reveal in Finder.
  - They run off the main thread through `NSFileCoordinator`.
  - Open documents follow a rename (their URL changes). An open document that is trashed is handled by its file
    presenter, as when it is trashed in Finder.
- **Quick-open** (⌘P, EditorCore `FuzzyPath.swift`, `CommandPalette.swift`):
  - The palette gets a files mode: open tabs first, then indexed files. `>` switches to commands.
  - Scoring follows fzf v1: a forward pass finds the end of the first match, a backward pass finds the shortest
    start. Bonuses for the file name, its start, word starts and consecutive runs; penalties for gaps and length.
  - Ranking runs over parallel slices, each with its own top-k heap. Folders above 5,000 files rank on a background
    task; smaller ones rank synchronously.
  - The palette refreshes when the index changes while it is open.
- **Find in files** (EditorCore `FindInFiles.swift`, app `FindInFilesView.swift`):
  - Find in Files… (⇧⌘F) opens a Find Results tab with fields and checkboxes: Regex, Match Case, Skip Large Files.
  - Files are searched in parallel batches of 64 on a bounded task group. Results stream back in path order and the
    search can be cancelled.
  - Open documents are searched from their buffers, so unsaved edits count.
  - Files under 8 MB are read into a reused per-worker buffer (mapped pages). Larger files are mapped read-only.
  - Literal search scans in place (case-insensitive folds the worker's copy). Regex uses the Phase 4 PCRE2 engine.
  - A NUL in the first 8 KB marks a file as binary and skips it.
  - Limits: 10k matches per file, 200k in total.
  - Results are a flat table with a header row per file. Previews are built only for visible rows, from the buffer
    or by a background `pread`.
  - Matched file paths are kept in the results view's own arena, not as `String`/`URL` per file.
  - The index is built before a search starts. A search requested during the walk waits for it.
- **Replace in files**:
  - Asks for confirmation, then opens every matched file as a tab.
  - Each file gets one `Document.replaceAll`, so one undo step per file. Tabs are left dirty; nothing is written
    to disk.
- **Session**:
  - The manifest gains optional `folderPath`, `folderBookmark`, `sidebarWidth` and `sidebarHidden`. The schema
    version is unchanged; older manifests load.
  - Restore resolves the bookmark and reopens the folder with its tabs. A session with only a folder (no tabs)
    restores too.
  - The Find Results tab is not stored.
- **Measurement tooling**:
  - `scripts/gen-fixtures.sh` adds two fixtures:
    - `folder-100k`: 100k files of 200 B.
    - `folder-50k-1g`: 50k files of about 21 KB.
    - Both include `.git`, a gitignored `build/`, `.cache`, `*.tmp` and `*.png`.
  - `scripts/measure-folder.sh` (bench `folder` event):
    - tree shown, index time and footprint
    - quick-open
    - external create/rename/delete latency
    - find in files and the footprint after it
  - `scripts/hotexit-harness.sh --folder`.
- **Tests:**
  - EditorCore, 118 tests in total. New suites (`FolderTests.swift`): `PathListTests`, `IgnoreTests`,
    `FolderScannerTests`, `FuzzyPathTests`, `FindInFilesTests` (unsaved buffers, regex, case folding, binary, limits,
    cancel).
  - Perf: `FolderPerfTests` (index of 100k, quick-open over 100k, find in files over 1 GB).
  - App, 70 tests in total (8 new in `FolderTests`): open folder shows sidebar and index; external changes within
    1 s; quick-open; find in files with unsaved edits; replace in files opens dirty tabs; rename and trash follow
    open documents; last tab closed keeps the folder window; folder session round trip.

## Exit criterion status

| PLAN Phase 5 item | Status |
|---|---|
| Folder budgets pass on a 100k-file fixture | **PASS** for tree shown (55 ms), index (506 ms) and memory (+13.0 MB). Find in files over 1 GB / 50k files: **PASS in EditorCore** (1.69 s), **FAIL in the app on this machine** (22.4 s), from Microsoft Defender's per-open scanning of the app process. See measurements. |
| External create/rename/delete shows in the tree within 1 s | **PASS.** Max 168.6 ms across 30 operations on both fixtures (app test checks it as well). |
| Find in files includes unsaved edits | **PASS.** App test `testFindInFilesIncludesUnsavedEdits` and EditorCore `FindInFilesTests`. |
| Folder and its tabs return after `kill -9` | **PASS.** `scripts/hotexit-harness.sh 20 1 --folder`: see measurements. App test `testFolderSessionRoundTrip`. |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (118 EditorCore, 19 SessionCore, 70 app). |

## Measurements vs budgets

Setup:

- MacBook Air M3 (Mac15,13), 16 GB, macOS 26.7.3, Release build, sandboxed, `scripts/measure-folder.sh`. Two runs
  (`build/measure-folder-1.jsonl`, `build/measure-folder-2.jsonl`); the table uses the second, the first agrees
  (noted where it differs).
- Screen locked, as in earlier phases.
- Folders are opened by Apple Event (as from Finder), `folder-100k` first, then `folder-50k-1g` replaces it in the
  same window.
- Footprint "before" is the settled footprint of the window just before the folder opens.

| Metric | Budget | Measured |
|---|---|---|
| Open folder of 100k files: tree shown (top level) | < 100 ms | 54.6 ms (run 1: 51.4) |
| Folder index of 100k files complete | < 2 s | 506 ms (run 1: 631); 6.9 MB path arena |
| Memory, folder of 100k files indexed | < 20 MB above baseline | +13.0 MB (34.3 → 47.2 MB; run 1 +12.9) |
| External create / rename / delete shown (100k) | < 1 s (PLAN 8) | max 57 / 119 / 114 ms |
| External create / rename / delete shown (50k, 1 GB) | < 1 s | max 98 / 169 / 104 ms |
| Quick-open, 6 queries over 100k files | — | 0.41–0.87 ms each (50k-1g: 1.0–3.3 ms) |
| Find in files, literal, 1 GB across 50k files, EditorCore perf test | < 2 s | 1.69 s average of 5 (1.65–1.80) |
| Find in files, same, in the app | < 2 s | 22.4 s (run 1: 25.0 s). See below. |
| Find in files, literal, 100k small files, in the app | — | 20.6 s (run 1: 26.1 s) |
| Footprint after the 1 GB find (results tab open → closed) | — | 54.8 → 82.2 → 76.1 MB |
| `kill -9` with a folder (`scripts/hotexit-harness.sh 20 1 --folder`) | folder and tabs return | 20/20 runs OK: folder, file count, sidebar state, tabs and text restored. Lost typing max 6.52 s, median 0.89 s (the harness checks the Phase 2 debounce bound). Commit main-thread p99 0.36 ms. |

Other numbers:

- EditorCore perf tests (Release, `scripts/test.sh --perf` / `FolderPerfTests`): index of 100k files 137 ms;
  quick-open of 5 queries over 100k files 2.4 ms in total.
- Indexing the 50k / 1 GB fixture: 697 ms, +2.2 MB (it replaces the 100k index, so the delta is the difference).
- Earlier runs before the event filter (below) had one delete at 1.2 s on the 1 GB fixture. None since.

### Find in files in the app (not met on this machine)

The same search over the same fixture takes 1.65–1.80 s in the `swift test` process and 20–130 s in the app across
runs during this phase. Microsoft Defender (endpoint security) runs on this machine and scans the files the app opens;
the xctest process is not slowed the same way. That is the most likely cause, by elimination: same code, same files,
warm cache, and the app's own search work is the same. `cat` over the same tree was also extremely slow, which is why the warm-up step was removed from
`measure-folder.sh`. Defender was left as is.

Control measured at the gate: a plain C program (not sandboxed, not the app) that opens and `read`s each indexed
file with 8 threads and `memmem`s for "needle" takes 20.9–22.3 s over `folder-50k-1g` and 20.5 s over the 200-byte
files of `folder-100k` (single thread over 1 GB: 116 s); `grep -rl` takes 20–30 s. The cost is per file opened, not
per byte, and the app is no slower than this floor. So the app adds no measurable time on this machine.

What was changed during the phase that did help elsewhere:

- FSEvents metadata events (the access-time update from every read) are no longer applied to the index.
- Gitignore files are read with an `fstat`-sized buffer (was 1 MB per read) and cached per directory.

Need: a measurement on a machine without endpoint scanning (Manual checks).

### Memory after find in files

- Footprint grows from 54.8 MB to 82.2 MB with 184,921 results open. Closing the results tab gives back 6 MB, to
  76.1 MB. `malloc_zone_pressure_relief` returns nothing more. `footprint` shows the rest as `MALLOC_SMALL` dirty
  pages: 15 MB in use, 56–72 MB free in malloc.
- The core test does not reproduce it (4 MB in use, 22 MB free, the same before and after the search). The 22 MB
  free is there after the index build, before any find.
- Allocation churn in `searchBatch` was reduced (reused C path buffer, reused scratch arrays copied out at exact
  size, no `ByteSource` on the literal path, file buffers in mapped pages). The core numbers did not change.
- Most likely: per-file `open` and Defender work in the app, plus result arrays allocated on worker threads and
  freed on main (the Phase 4 pattern). Not proven. Deferred.

### Gate re-verification

Same machine, from a clean state (`build/` and `Packages/EditorCore/.build` removed):

- `scripts/build.sh` passes. `scripts/test.sh` passes: 118 EditorCore, 19 SessionCore, 70 app.
- `scripts/measure-folder.sh`, two runs:

| Metric | Budget | Run 1 | Run 2 |
|---|---|---|---|
| 100k: tree shown | < 100 ms | 57.9 ms | 8.5 ms |
| 100k: index complete | < 2 s | 705 ms | 730 ms |
| 100k: footprint above baseline | < 20 MB | +12.9 MB (34.7 → 47.6) | +13.0 MB (34.9 → 47.8) |
| 100k: external create / rename / delete, max | < 1 s | 61 / 88 / 125 ms | 61 / 121 / 126 ms |
| 50k-1g: external create / rename / delete, max | < 1 s | 101 / 163 / 103 ms | 97 / 174 / 169 ms |
| Quick-open per query, 100k | — | 0.47–0.81 ms | 0.43–0.88 ms |
| Find in files 1 GB / 50k, in the app | < 2 s | 24.6 s | 22.1 s |
| Find in files 100k small files, in the app | — | 25.5 s | 20.8 s |
| Footprint after the 1 GB find (open → results closed) | — | 81.0 → 74.9 MB | 82.3 → 76.2 MB |

- `FolderPerfTests` (release): find in files 1 GB / 50k 1.67 s average of 5 (1.65–1.70); index of 100k 136 ms;
  quick-open of 5 queries 2.3 ms.
- `scripts/hotexit-harness.sh 20 1 --folder`: 20/20 OK. Lost typing max 6.53 s, median 0.99 s (within the
  Phase 2 bound the harness checks). Commit main-thread p99 0.35 ms.
- The app's index time is higher than the 506 ms first recorded but well inside the budget. The in-app find in
  files number is the environment floor described above (Manual checks).

## Deviations from PLAN

- **`readdir` rather than `getattrlistbulk`/`FileManager`.** `readdir` with `d_type` gives name and type with no
  extra calls. The index meets its budget at 137 ms (core) / 506 ms (app) for 100k files.
- **Binary files:** the index skips binary files by extension. Find in files also skips files with a NUL in the
  first 8 KB. UTF-16 files are therefore skipped as binary, and other non-UTF-8 files are searched as raw bytes.
- **Sidebar shows gitignored files.** They are left out of the index (quick-open, find in files) only, like most
  editors. Hidden directories and user excludes are hidden in the sidebar as well.
- **Results tab:** a flat table with a header row per file, not a collapsible outline. It is not part of the
  session.
- **Links to directories are not followed** in the index (avoids cycles and leaving the granted tree).
- **User exclude list** is set with `defaults write org.cleaneredit.CleanerEdit FolderExcludePatterns`. There is no
  Settings window yet (Phase 9).
- **Rename and New File** ask for the name in a modal alert with a text field, not by editing in the outline.
- **Opening a folder in a window that has one** replaces it. Asking "replace or new window" and Open in New Window
  come with multiple windows (Phase 8, PLAN 3.13).
- **Sidebar expansion is not persisted** in the session (width and hidden state are).
- **Search before the index is built** waits for the walk instead of searching a partial list.
- **Find in files budget** is met in EditorCore but not in the app on this machine (above).

## Deferred

- Find in files in the app on a machine without endpoint scanning (measure); reduce the retained malloc after a
  large find (above).
- Folder previews and the index are not yet dropped on memory pressure (PLAN 3.12 memory-pressure source lists
  "folder previews"; previews are not cached, so only the index would apply).
- Collapsible result groups; result tab in the session.
- In-place rename in the sidebar; drag and drop to move files; multi-file New Folder.
- Settings UI for the exclude list and for gitignore on/off (Phase 9).
- Expanded sidebar folders in the session.
- Markdown preview images from the open folder (Phase 7).

## Manual checks (not done; need a person)

- VoiceOver over the sidebar (outline rows, context menu), the quick-open file list and the Find Results table.
- Visual check of the sidebar on screen: source-list style in light and dark, divider drag, selection colors.
  Measurements ran with the screen locked.
- Move to Trash in the sandboxed build lands in the user's Trash and can be put back from Finder.
- Find in files timing on a machine without Microsoft Defender or other endpoint scanning (budget < 2 s for 1 GB
  across 50k files).
- Opening a folder from Finder (drop on the Dock icon) and after relaunch with the bookmark on a clean install.
- Clean-machine install and notarization (no Developer ID; signing is ad hoc).
