# Phase 2 — Hot exit

Branch `phase-2-hot-exit`. PLAN section 8, Phase 2 (with 5, 4 File access, 3.12).

## What was built

- **SessionCore** (new target in the `EditorCore` package, unit-tested with `swift test`; separate from EditorCore
  because it uses Foundation for property lists, which EditorCore avoids per PLAN 3.12):
  - `SessionManifest` / `TabRecord`: window frame, tabs in order, active tab; per tab id, display path,
    security-scoped bookmark, encoding + BOM, read-only, dirty, missing-on-disk, snapshot name + length,
    selection, scroll anchor (byte offset, pixel offset, horizontal), fingerprint of the file the buffer is based on.
  - `SessionStore`: `session.plist` as a binary-plist envelope (schema version, FNV-1a checksum, payload);
    `session.plist.bak` is the previous generation. Snapshots, then manifest; every file temp name → fsync →
    rename (+ directory fsync for the manifest). Load falls back to `.bak` when the manifest is missing, corrupt, of
    another schema, or references a snapshot that is missing or has the wrong length. Snapshots no manifest
    references move to `buffers/orphaned/` (kept 7 days); older generations' snapshots superseded by a valid
    manifest are deleted, as are leftover temp files. A commit deletes snapshots referenced by neither the new nor
    the previous generation.
  - `FileFingerprint`: size, mtime (s + ns), FNV-1a over up to three 4 KB samples (start, middle, end).
- **EditorCore**: `DocumentIO.loadSnapshot` (bytes as stored, no detection or BOM stripping),
  `EditBuffer.markUnsaved`.
- **App**:
  - `SessionController`: debounced capture (1 s after the last change, at most 10 s during continuous changes), plus
    immediate capture on tab switch and app deactivation, synchronous on sleep and quit. Text edits, selection moves,
    scrolling, tab add/close/move/switch and window move/resize all feed the same debounce. The capture runs on the
    main thread and only builds records and takes immutable `PieceTree` snapshots; a serial utility queue creates
    missing bookmarks, writes the snapshots of changed buffers and commits the manifest. A snapshot is rewritten only
    when its buffer version changed.
  - Snapshots only for untitled (non-empty) and dirty buffers; clean files reopen from disk through their bookmark.
  - Restore at launch (`applicationWillFinishLaunching`, before files from the launch event): window frame, tabs in
    order, the active tab loaded, the rest lazily on activation (PLAN 3.12). Restored tabs show their dirty dot
    before loading. Bookmarks are resolved on activation, refreshed when stale, and the security scope is held
    by the document until the tab closes.
  - Conflicts on restore (PLAN 5): dirty buffer + file changed → unsaved text restored, tab flagged, sheet with
    **Keep My Changes / Reload / Open Both** (Open Both moves the unsaved text to a new Untitled tab and reloads
    this one; also used for runtime conflicts now). File missing or bookmark dead → text restored as unsaved, with
    the old path, "Deleted on disk". Clean file changed → just opens the new contents. A Reopen with Encoding is kept
    while the file's fingerprint is unchanged.
  - Quit never prompts; it writes the session synchronously. Closing a tab or the window still asks about unsaved
    changes (an explicit discard). Closing an unloaded restored dirty tab loads it first so the question is asked.
  - **File → Recover Unsaved Buffers…** (enabled when orphans exist): opens each orphaned snapshot as an Untitled
    tab, writes the session, then deletes the recovered orphans.
  - Session location: the container's Application Support/`CleanerEdit` (as before, which also holds clones);
    `--session-name <n>` uses `CleanerEdit-<n>` (harness); hosted unit tests use `CleanerEdit-tests` and never restore
    or autosave.
- **Harness**: `scripts/hotexit-harness.sh [runs] [first-seed]` (+ `scripts/hotexit_harness.py`, app modes
  `--hotexit-drive` / `--hotexit-verify` in `HotExitHarness.swift`). Per run, on the sandboxed Release build:
  1. 14 files are written (UTF-8 LF, UTF-8 CRLF, Windows-1252, UTF-8 with BOM, some with CJK and emoji; 3 to
     1200 lines) and opened by Apple Event (sandbox grants as from Finder); the app adds 6 Untitled tabs (20 tabs),
     writes the session once, reports "ready".
  2. The driver edits through the editor's own commands at random (typing incl. multi-byte, delete, newline, caret
     and selection moves, page down, scroll, tab switch, pauses of 1.2–2.5 s), logging the active tab's text hash,
     selection and scroll after every step. One seed in four is "continuous": no pauses or tab switches, so only
     the 10 s maximum delay bounds the loss.
  3. SIGKILL after a random 0.2–12 s (16 s for continuous runs), relaunch with `--hotexit-verify`: the app restores
     normally, then reports every tab, saves every dirty file tab in place (bookmark, no panel) and quits.
  4. Pass: 20 tabs in order (files by real path, Untitled by position), none failed to load, no conflict or missing
     flags; each tab's text, selection and scroll, and the active tab, equal their state at some moment between
     G and the kill, where G is the latest moment the debounce guarantees was captured (kill − 10 s, any step
     followed by a pause > 1 s, any tab switch; each with 0.5 s slack for the write); changed text restored as
     dirty; every save succeeds and the file on disk decodes to the restored text.
  - Negative control: `--debounce-override 4` (a 4 s debounce in the app) fails runs as it should. Gate re-run:
    4 of 30 seeds (1000–1029) failed with lost text, the rest were continuous runs or saved by tab switches. In one
    earlier 6-seed control run, seed 1000 instead failed with "tab count 19 != 20" (one tab not restored); it did not
    recur in 37 further runs of that seed range, and the harness kept no artifacts of it, so its cause is unknown
    (see Open issues).
- **Tests**: 13 SessionCore tests (round trip, empty directory, corrupt manifest → `.bak` with the newer snapshot
  orphaned, missing and truncated snapshot → `.bak`, uncommitted snapshot → orphan and temp files removed, an
  existing orphan not overwritten, generation cleanup, superseded snapshots not orphaned, 7-day expiry, schema check,
  fingerprint, FNV reference values); 2 EditorCore tests (snapshot load, `markUnsaved`); 6 app tests
  (`SessionTests`: tabs/text/selection/scroll round trip with lazy loading, snapshot reuse and save-in-place of a
  restored dirty file; conflict + Open Both; deleted file; clean file changed; encoding kept; debounce and the
  maximum delay).

## Exit criterion status

| PLAN Phase 2 item | Status |
|---|---|
| Automated: 20 tabs incl. untitled and dirty, `kill -9` at a random moment, relaunch | PASS: `scripts/hotexit-harness.sh 100` |
| All tabs, text, cursors and scroll return | PASS in 100 / 100 runs (6,602 scripted steps in total) |
| At most one debounce interval lost | PASS by the definition above (see measurements); 0 runs lost anything older than G |
| Saved files writable again without a panel | PASS: every restored dirty file tab saved in place through its resolved bookmark in every run |
| 100 runs, 0 failures | **PASS: 100 runs (seeds 1–100), 0 failures**; gate re-run also 50 / 50 (seeds 2000–2049) and 3 / 3 (5000–5002) |
| All tests pass | PASS: `scripts/build.sh`, `scripts/test.sh` (64 EditorCore + 13 SessionCore tests, 40 app tests) |

## Measurements vs budgets

MacBook Air M3, macOS 26.7.3, Release build, sandboxed. From the gate's 100-run harness, seeds 1–100
(`build/hotexit/results.jsonl`, 824 session commits):

| Metric | Budget | Measured | Result |
|---|---|---|---|
| Autosave main-thread time (capture, 20 tabs) | < 1 ms | p50 0.10 ms, p99 0.36 ms, max 0.52 ms | PASS |
| Writer time per commit (off main: bookmarks, snapshots, fsyncs, manifest) | — | p50 9.2 ms, p99 68 ms, max 115 ms | — |
| Typing lost after `kill -9`, runs with pauses / tab switches (75 runs) | ≤ one debounce interval | max 2.28 s (45 runs lost something; loss is the typing since the last ≥ 1 s pause) | PASS (note 1) |
| Typing lost, continuous-typing runs (25 runs) | ≤ 10 s maximum delay | max 10.01 s | PASS (note 1) |
| Orphans after a kill | — | 0 in 100 runs (no kill landed between a snapshot and its manifest) | — (orphan path unit-tested) |
| Footprint, 20-tab harness session restored (one active, small files) | 30 tabs < 60 MB | 20–22 MB (`footprint`, 5 s after launch, 3 launches) | indicative only (note 2) |

Notes:
1. "One debounce interval" read per PLAN 5 When: a capture happens 1 s after the last change and at least every
   10 s, so a kill loses at most the edits since the last pause of more than 1 s, and never more than 10 s of
   continuous typing (plus the writer's time to get that capture on disk, tens of ms). The 2.28 s in a paused run
   was an uninterrupted burst of steps (no 1 s gap); the 10.01 s was a continuous run killed about 10 ms after its
   10 s capture fired, before that capture was on disk. Both are inside the bound the harness checks (0.5 s slack for the write).
2. Not the PLAN 7 setup (30 tabs, fixed fixture); 20 harness tabs of up to ~100 KB. The cold-start budget with
   restored tabs was not measured this phase.

## Deviations from PLAN

- **Snapshot names `buffers/<id>.<rev>.txt`**, not `<id>.txt`: each generation's manifest names the exact snapshot it
  was written with, so a crash between rewriting a snapshot and committing the manifest cannot pair new text with
  an old selection, and the old file stays valid for the `.bak` generation. Superseded revisions are deleted once
  neither generation references them.
- **No large tier yet** (clone + add buffer + piece list, PLAN 5 Two tiers): Phase 2 is the small tier only, and a
  large dirty or untitled buffer is snapshotted as full text too (written off the main thread, but proportional to
  its size on every capture). The append-only journal is Phase 3. Clones and transcoded files are still deleted at
  launch since no manifest references them.
- **Manifest fields not stored**: wrap and syntax (features that do not exist yet, Phase 6/8); line endings are
  re-detected from the snapshot text (the stored text keeps its line endings, so detection gives the same result).
- **fsync, not `F_FULLFSYNC`**: as PLAN 5 says. `kill -9` cannot lose written data either way; power loss can still
  lose the drive's write cache on macOS, which `F_FULLFSYNC` would cover at a cost of tens of ms per file.
- **A clean file that can no longer be opened** (missing, bookmark dead) is dropped with an error on activation
  instead of a "file unavailable — locate…" tab (PLAN 4 File access): there is no text to keep, and the Locate
  panel is deferred. Unsaved text is always kept (restored as a dirty buffer with its old path).
- **Window close still asks** about unsaved changes (only quit is silent): closing the window closes every tab.

## Open issues

- The one "tab count 19 != 20" failure in a negative-control run (above). Not seen in 153 default-debounce runs
  (seeds 1–100, 2000–2049, 5000–5002) nor in 37 further control runs. A likely mechanism is the active tab failing
  to load on restore (bookmark resolution or file access), which removes it; the harness should keep the session
  directory and the verify output of failed runs so a recurrence can be diagnosed.

## Deferred

- Phase 3: large-tier session storage (clone + append-only add buffer + piece list), so dirty multi-GB buffers do
  not rewrite their full text on every capture; hot-exit harness with a dirty 1 GB buffer (Phase 3 exit criterion).
- "Locate…" for tabs whose file is gone and has no unsaved text (PLAN 4).
- Cold-start and memory budgets with 30 restored tabs, measured on the PLAN 7 fixture (Phase 8 gate, or earlier
  with a bench mode that restores a generated session).
- Folder in the session (Phase 5).

## Signing

Unchanged: Debug and Release ad-hoc with `App/CleanerEdit-AdHoc.entitlements`; Distribution prepared, not run. The
harness runs the sandboxed, hardened Release build, so bookmark creation, resolution and save-in-place were
exercised under the real sandbox (files granted by Apple Event, as from Finder).

## Manual checks (not claimed)

1. Quit with unsaved Untitled and dirty file tabs from the menu, Dock and logout/restart; relaunch: everything
   returns, no prompts.
2. Power loss / forced shutdown (hold the power button) during typing: at most the last debounce interval lost.
3. Sleep the Mac with unsaved edits, then kill the app while asleep or after waking.
4. Rename and move a file in Finder while the app is not running, then relaunch: the tab follows (bookmark), and a
   dirty restored tab saves to the new location without a panel.
5. Delete a file whose tab has unsaved text while the app is not running: the tab returns as "Deleted on disk"
   with the text; Save As works.
6. Edit a file in another editor while CleanerEdit is quit with unsaved changes to it: on relaunch the conflict
   sheet appears when the tab is activated; try Keep My Changes, Reload (Undo brings the text back) and Open Both.
7. Recover Unsaved Buffers… with real orphans (e.g. after deleting `session.plist` by hand) and the 7-day expiry.
8. Restore with a file on an external or network volume that is not mounted at launch.
