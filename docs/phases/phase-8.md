# Phase 8 — Windows

Branch `phase-8-windows`. PLAN section 8, Phase 8 (with 3.13 Windows, 3.10 Shell, 3.11 folders, 3.12 memory, 5 session).

## What was built

- **`WindowManager`** (`App/Sources/WindowManager.swift`, new): owns every editor window in most-recently-focused
  order (`current` is the front one). It replaces `AppDelegate.mainWindow`, the one-window assumption of Phases 1–7.
  - `newWindow(frame:show:)`: a new window, cascaded from the current one; `register(_:)` wires a controller to the
    manager and session and drops it from the list when it closes.
  - `locate(_ url:)` and `locate(tabID:)`: the window and tab showing a file or tab, across all windows.
  - `open(_:inNewWindow:)` routes opened files and folders:
    - The first folder goes to the current window. If that window already has a folder, the user chooses
      **New Window / Replace / Cancel** (PLAN 3.13).
    - Each further folder in the same open (a multi-folder Finder drop) gets its own window, since there is one
      folder per window.
    - A folder that is already open in a window brings that window forward instead.
    - Files go to the window that got the first folder, else to the current window. A file that is already open
      in another window is focused there and never opened twice (one buffer per file).
  - `move(_:to:at:)` and `moveToNewWindow(_:topLeft:)` move a `Tab` and its `Document` as-is: unsaved text, undo
    history (in the buffer), selections, and scroll (`Tab.viewState`). Results tabs stay in their window because
    they belong to its folder.
- **Window commands** (`MainMenu.swift`, `AppDelegate.swift`):
  - File › New Window (⇧⌘N), File › Open in New Window… (⌥⌘O).
  - Holding Option while confirming the Open panel or Open Folder panel, or on a Finder / Dock drop or Open Recent,
    opens a new window.
  - View › Enter Full Screen (⌃⌘F).
  - Window menu: Move Tab to New Window, Bring All to Front, and AppKit's own window list (`windowsMenu`). ⌘` cycles
    through windows (AppKit).
- **Tab drag between windows** (`TabBarView.swift`): dragging along the bar still reorders. Once the pointer leaves
  the bar vertically, a dragging session starts that carries the tab id (`org.cleaneredit.tab`, within the app
  only).
  - Every tab bar accepts the drop and shows an insertion mark; the drop moves the tab there.
  - If nothing accepts the drop, the tab becomes a new window at the drop point. If it was the only tab of a
    window without a folder, the window itself moves there instead.
- **`MainWindowController`**:
  - `manager` and `detach(_:)` (remove a tab without closing it; like closing, removing the last tab closes a
    window without a folder).
  - `windowDidBecomeMain` updates the focus order; `normalFrame` and `isFullScreen` feed the session.
  - Occlusion and minimize handling drives `EditorView.isHiddenFromScreen`.
  - `open(_:)` returns the window that shows the file. Sidebar, quick-open, find results and Replace in files
    therefore act in whichever window already has the file.
  - `folderBuffers()`, `openBuffer` and `loadedDocument(for:)` use the documents of every window, so find and
    replace in files see unsaved text in other windows. Each window keeps its own tab bar, folder, sidebar,
    quick-open scope, find bar, palette and preview.
- **Shared rendering state** (PLAN 3.13 RAM): the Metal device, pipeline and glyph atlas were already shared
  (`Renderer.shared`; the atlas key includes the backing scale). The shaped-line cache is now shared too.
  `LineShaper.shared(scale:)` keeps one shaper per backing scale, and its cache is keyed by text, not by document.
  A scale change no longer purges the shared atlas.
- **Drawables of hidden windows** (`EditorView.isHiddenFromScreen`): when a window is minimized or fully occluded
  (`NSWindow.occlusionState`), its layer's drawable size drops to 1×1 and one 1×1 frame replaces the last full-size
  one. No frames are drawn while the window is hidden. When it shows again, the size is restored and a frame is
  drawn at once.
- **Session, schema 2** (`SessionCore/SessionStore.swift`):
  - `SessionManifest.windows: [WindowRecord]`, front to back. Each `WindowRecord` holds the frame (the frame
    before full screen when in full screen), the screen (`ScreenRecord`: display ID and visible frame), the
    full-screen state, the folder path and bookmark, sidebar width and visibility, the tabs and the active tab.
  - A schema 1 manifest (Phases 2–7) is read as one window, so existing sessions survive the update.
  - `WindowPlacement.frame` puts a restored window back on its own screen at the same relative place, even if the
    screens were rearranged. Otherwise it keeps the frame if that is on any screen, else uses default placement.
  - `SessionController` captures every window. It finds tabs by id in any window when a commit lands, so a tab
    moved while its snapshot was being written keeps its snapshot.
  - `AppDelegate.restore` recreates windows back to front (the front one ends up key), each with its frame,
    folder, tabs and active tab. Only each window's active tab is loaded. Full screen is applied after every window
    is placed.
  - **Bug found and fixed while building this**: restoring window by window let each window's tab activation
    commit a generation holding only the windows restored so far. The next commit then deleted the snapshots of
    windows not yet restored. `SessionController.isRestoring` now holds captures until all windows exist, then
    captures once.
- **Hot-exit harness, multi-window** (`HotExitHarness.swift`, `scripts/hotexit_harness.py`, `--windows W`):
  - The script writes W folders of 5 files each and opens them all by Apple Event. The app puts each folder in its
    own window, moves each file into its folder's window (exercising `move`) and adds 2 Untitled tabs per window.
  - During the run it also brings other windows forward and moves the active tab to another window at a random
    position, besides the earlier edits, caret moves, scrolls and tab switches.
  - Tabs are identified by session id and windows by folder. The check accepts any logged layout (windows, tabs in
    order, active tab per window) and any per-tab state between G and the kill, as in Phase 2.
  - A tab moved between windows counts as an immediate capture, like a tab switch.
  - The earlier modes (default, `--folder`, `--large`) run through the same id-based check.
- **Measurement** (`Bench+Windows.swift`, `scripts/measure-windows.sh`): after the first empty window,
  `--bench-windows N` opens N more empty windows and reports the settled footprint after each. It then minimizes
  them, shows them again and reports the footprint each time.
- **Tests**:
  - SessionCore `SessionWindowsTests` (4 tests): multi-window round trip, a missing snapshot in any window falls
    back to `.bak`, schema 1 upgrade, window placement.
  - App `WindowsTests` (9 tests):
    - a file already open is focused, not duplicated;
    - moving a dirty tab keeps the buffer, text, selection, scroll and undo/redo;
    - moving the last tab closes a window that has no folder;
    - reorder and move to a new window;
    - folder routing (New Window / Replace / already open / Open in New Window / several folders at once);
    - find in files sees unsaved text in other windows;
    - 3-window session round trip (folders, frames, order, lazy loading, text);
    - snapshot bookkeeping for a tab moved during a commit;
    - shared shaper and drawable release.
  - Existing session tests now go through a `WindowManager` (`App/Tests/TestSupport.swift`).

## Exit criterion status

| PLAN Phase 8 item | Status |
|---|---|
| `kill -9` harness with 3 windows (each with a folder and dirty/untitled tabs) restores everything | **PASS: `scripts/hotexit-harness.sh 30 1 --windows 3`: 30 / 30 runs.** Each run has 3 windows, each with a folder (5 files), its files and 2 Untitled tabs (21 tabs in all); windows, folders, sidebars, tab order, active tabs, text, selections and scroll were restored, and dirty files saved in place. |
| Moving a dirty tab between windows keeps its content and undo | PASS: `WindowsTests.testMovingADirtyTabKeepsContentUndoSelectionAndScroll`. Also every harness run moves tabs (dirty and untitled) between windows before the kill. |
| Each extra empty window adds < 15 MB footprint | PASS as measured, but with a caveat: 12.3–13.1 MB per window (mean 12.8). The screen was locked, so the bench rendered offscreen and layer drawables were not exercised. See Measurements. |
| Earlier hot-exit and folder tests still pass | PASS: harness default 20 / 20, `--folder` 10 / 10, `--large` 3 / 3; `scripts/test.sh` green (see below). |
| Build and tests | PASS: `scripts/build.sh`; `scripts/test.sh` (EditorCore 135 Swift Testing + 9 XCTest, SessionCore 23, MarkdownCore 10, app 103 = 101 unit incl. 9 `WindowsTests` + 2 `RenderPerfTests`, 0 skipped). |

Negative control: `scripts/hotexit-harness.sh 6 1000 --windows 3 --debounce-override 4` failed 2 of 6 runs with
lost text, as it should. The other four were continuous runs or were saved by an immediate capture.

## Measurements vs budgets

MacBook Air M3, macOS 26.7.3, Release build, sandboxed. Raw files are in `build/hotexit-p8/` and
`build/measure-windows.jsonl`; `build/` is not committed.

| Metric | Budget | Measured | Result |
|---|---|---|---|
| Footprint per extra empty window | < 15 MB | +13.1, +12.9, +12.3, +12.8 MB (37.9 → 89.0 MB for 1 → 5 windows; settled 3 s each) | PASS (note 1) |
| Footprint, extra windows minimized | released drawables | 89.1 MB (no change); 4 / 4 views marked hidden | not measurable here (note 1) |
| Session capture main-thread time, 3 windows / 21 tabs (549 commits) | < 1 ms | p50 0.05 ms, p99 0.69 ms, **max 1.59 ms** (1 of 549 over 1 ms) | p99 PASS, max MISS (note 2) |
| Writer time per commit, 3 windows | — | p50 10.6 ms, p99 43.9 ms, max 57.5 ms | — |
| Typing lost after `kill -9`, 3 windows | ≤ debounce bound | max 9.43 s (continuous runs, 10 s cap), median 1.01 s | PASS (the harness checks the Phase 2 bound) |
| Earlier modes (regression) | — | default: capture p99 0.50 ms, max 0.52 ms; `--folder`: p99 0.54 ms; `--large`: 1 GB restore load p50 9.5 ms, capture max 1.26 ms (1 of 39) | — |

Notes:
1. The screen was locked during every measurement in this phase, so `Bench` rendered into an offscreen texture.
   It does this whenever the screen is locked, because presents never complete then.
   - The 12.8 MB per window is therefore the window's own cost (AppKit window backing, tab bar material, editor
     view, one offscreen texture of 1280×792 px), not the cost of CAMetalLayer drawables.
   - On an unlocked screen each visible window also holds up to `maximumDrawableCount` = 3 drawables. At a 2×
     scale and 1000×720 pt, each drawable is about 11 MB, so the < 15 MB budget is at risk while windows are
     visible.
   - The drawable release for minimized and occluded windows is implemented and unit-tested (layer size 1×1), but
     its footprint effect could not be measured in offscreen mode, which has no drawables. This needs a run of
     `scripts/measure-windows.sh` on an unlocked screen (Manual checks).
   - A trial with layer rendering forced on the locked screen got no first present, so the bench
     cannot proceed. That variant was not kept.
2. The one capture over 1 ms (seed 10) wrote one snapshot. Across 3 windows the capture adds per window: frame
   string, screen lookup (`deviceDescription`), folder record. The Phase 3 large harness has a similar outlier
   (1.26 ms). It is not fixed in this phase; see Deferred.

## Gate re-verification

Independent re-run on the same machine (screen locked again), from a clean state (`build/` and package `.build/`
removed):
- `scripts/build.sh` and `scripts/test.sh` pass, with the counts in the table above.
- `scripts/hotexit-harness.sh 30 1 --windows 3`: 30 / 30 runs. Lost typing max 9.43 s, median 1.00 s. Capture
  main-thread time p50 0.06 ms, p99 0.66 ms, max 1.94 ms (2 of 497 commits over 1 ms; same known outlier, see
  Deferred). Writer p50 11.1 ms, p99 50.3 ms, max 75.5 ms.
- Earlier modes: default 20 / 20 (capture max 0.84 ms), `--folder` 10 / 10 (max 0.67 ms), `--large` 3 / 3 (1 GB
  restore load p50 9.5 ms, capture max 0.83 ms).
- `scripts/measure-windows.sh ... 4`, twice: +13.2, +12.8, +12.8, +12.9 MB and +13.3, +12.8, +12.8, +12.8 MB per
  extra window (37.0–37.2 → 88.7–88.9 MB for 1 → 5 windows; `footprint` reports 88 MB). Offscreen render target
  again (note 1), so the drawable caveat and Manual check 1 still apply.

## Deviations from PLAN

- **Manifest schema 2** instead of growing the schema 1 fields. One window's fields moved into `WindowRecord`;
  schema 1 manifests are still read, as one window, so this does not break existing sessions.
- **Files and multi-folder opens**:
  - Files go to the window that received the first folder of the same open, not always to the current window.
    This way "Open in New Window" with a folder and its files puts them together.
  - Each extra folder in one open (a Finder drop of several folders) gets its own window, because a window holds
    one folder (PLAN 3.11).
  - A Finder open delivers folders and files as separate Apple Events, so in that case files go to the current
    window (the last one opened).
- **Shaped-line cache purge on tab switch** is kept from Phase 4 even though the cache is now shared. A tab switch
  in one window clears lines another window may still show; they are reshaped on that window's next frame. This
  keeps the measured idle memory behavior of earlier phases. A per-window LRU would avoid it but would duplicate
  lines.
- **Window z-order** is stored (front to back) and restored, but the harness does not check it: bringing a window
  forward is only captured by the debounce, like a scroll.
- **Minimized state** is not stored; a window minimized at quit comes back as a normal window (PLAN 3.13 does not
  list it).

## Deferred

- Footprint per window with real CAMetalLayer drawables on an unlocked screen, and the measured effect of the
  drawable release for minimized and occluded windows (Phase 9 release gate, `scripts/measure-windows.sh`). If the
  budget is missed, the likely fixes are `maximumDrawableCount` = 2 while idle, or releasing drawables of
  background windows after an idle period.
- The session-capture max over 1 ms (1 of 549, plus one in the large harness): candidates are caching each
  window's screen record and frame string, which only change on move or resize.
- Tab drag visuals: no live preview window while dragging out (the drag image is the tab only), and no
  spring-loading of a background window's bar.
- A results (find in files) tab cannot move to another window, by design. It cannot be dragged out, and "Move Tab
  to New Window" is disabled for it.

## Manual checks (not done; need a person)

1. `scripts/measure-windows.sh build/measure-windows.jsonl 4` on an unlocked screen. Record the per-window
   footprint (budget < 15 MB) and the footprint with the extra windows minimized (drawables released).
2. Drag a tab:
   - within the bar (reorder);
   - to another window's bar (the insertion mark shows; the tab lands there with its text, undo, selection and
     scroll);
   - out onto the desktop (a new window at the drop point; the only tab of a window just moves that window).
3. ⇧⌘N, ⌥⌘O, Option held in the Open panel, Option-drop of files and folders on the Dock icon. Also open a folder
   into a window that has one, and try New Window / Replace / Cancel.
4. Window menu lists every window; ⌘` cycles through them; Bring All to Front.
5. Full screen:
   - Enter full screen in two windows, quit, relaunch: both return in full screen, and leaving full screen
     restores the pre-full-screen frames.
   - Do the same with a window on a second display; disconnect that display or rearrange the screens before
     relaunching.
6. Cover a window completely with another (or minimize it), then bring it back: its text reappears at once with no
   blank or stretched flash, and it does not redraw while hidden (Instruments, Metal System Trace).
7. Japanese IME marked text in one window, then switch to another window or drag the tab away: the marked text is
   cancelled cleanly.
8. VoiceOver: the window list in the Window menu, and moving focus between windows.
