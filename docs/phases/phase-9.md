# Phase 9 — Release

Branch `phase-9-release`. PLAN section 8, Phase 9, with 3.6 Accessibility, 3.12 speed and memory, 3.13 Windows,
4 distribution checklist and 7 budgets.

## What was built

- **Accessibility** (PLAN 3.6).
  - `EditorView+Accessibility.swift`: the editor is a full `NSAccessibility` text area over the same sliding
    window as text input, about 8 KB around the caret.
    - Value, character count, selected text, selected range and ranges (one per cursor).
    - Insertion-point line, line for an index, range for a line, and the composed-character range for an index
      (grapheme clusters, so emoji are one character).
    - Style range, string and attributed string for a range, range for a screen point, frame for a range, and
      the visible character range.
    - Editing through accessibility: `setAccessibilitySelectedText` replaces the selection, and
      `setAccessibilityValue` replaces the window's text, each as one undo step. Both are refused for read-only
      documents.
    - Value and selection changes post notifications (already since Phase 1).
  - EditorCore `TextWindow` has line APIs for this: `lineStarts()`, `line(forUTF16:)`, `utf16Range(forLine:)`.
    They replace the per-call scanning the view did before.
  - `TabBarView`: the bar is an `AXTabGroup`. Each tab is an element (`TabElement`):
    - a radio button with the role description "tab";
    - its label is the title plus ", edited" when unsaved, and its value is whether it is selected;
    - its frame is set; the press action selects the tab, and a "Close Tab" custom action closes it.
    The overflow button is also a child of the bar.
- **Settings window** (⌘,, `SettingsWindow.swift`, `Preferences.swift`). It is AppKit, not SwiftUI (see
  Deviations). It is built on first open and released when closed. Panes:
  - **General:**
    - Open files and folders in: Current window / New window. This applies to Finder, Dock and Open-panel
      opens; Option held does the opposite. The ⌥⌘O command still always opens a new window.
    - Check for updates automatically. This is Sparkle's own setting, enabled only when an updater runs
      (Distribution builds with a feed).
  - **Editor:** Show minimap. The setting is global now: View › Show Minimap and the checkbox both change it, and
    every window follows at once through `Preferences.didChange`.
  - **Folders:** the exclude list (gitignore patterns, one per line). Until Phase 5 it could only be set with
    `defaults write`.
  - **Acknowledgements:** third-party licenses (below).
- **Document types** (PLAN 4, `project.yml`):
  - Editor role with Default rank for `public.text`, plain text (UTF-8 and UTF-16), `public.source-code`,
    scripts, shell scripts, JSON, XML, YAML, CSS, CSV and TSV, logs, and Markdown.
  - `public.data` stays Alternate, so any file can be opened without the app becoming the default for unknown
    types. Folders open as a Viewer, also Alternate.
  - Markdown (`net.daringfireball.markdown`) is also imported as a type, with its extensions.
- **Privacy manifest** (`App/Resources/PrivacyInfo.xcprivacy`):
  - no tracking, no tracking domains, no collected data;
  - required-reason APIs:
    - FileTimestamp: 3B52.1 for files the user opened (fingerprints), C617.1 for session files in the
      container;
    - UserDefaults: CA92.1;
    - SystemBootTime: 35F9.1 (`CACurrentMediaTime`, which is `mach_absolute_time`, for elapsed time).
  - The Phase 0 clone spike used `statfs` (a DiskSpace API) only to compare volumes. It now compares `st_dev`, so
    the app uses no disk-space API.
  - Sparkle ships its own manifest.
- **Acknowledgements:** `scripts/gen-acknowledgements.sh` (with `scripts/tools/gen_acknowledgements.py`) writes
  `App/Resources/Acknowledgements.txt`, which is bundled and shown in Settings. It covers 29 components, each with
  its upstream URL, version and full license text:
  - PCRE2 10.49 and sljit (vendored);
  - tree-sitter 0.26.13 and swift-cmark 0.9.0 (SwiftPM checkouts);
  - Sparkle 2.10.1;
  - the 24 vendored grammar parsers, for 22 languages (Markdown and TypeScript have two each).
  An app test checks that every component is listed.
- **Sparkle and release pipeline** (`scripts/release/`; the exact human steps are in `docs/RELEASE.md`):
  - `build-release.sh VERSION BUILD`:
    - Needs `CE_TEAM_ID`, `CE_FEED_URL`, `CE_SPARKLE_PUBLIC_ED_KEY` and a Developer ID identity in the keychain,
      and refuses to run without them.
    - Archives the Distribution configuration, then re-signs Sparkle's XPC services, Autoupdate, Updater.app,
      the framework and the app, inside out with hardened runtime and secure timestamp, as Sparkle's sandboxing
      documentation prescribes.
    - Checks the signature, the sandbox, that no `get-task-allow` or `disable-library-validation` is present,
      and that `SUPublicEDKey` matches.
  - `make-dmg.sh`: a compressed APFS DMG with an Applications link, signed when `CE_SIGN_IDENTITY` is set, then
    `hdiutil verify`.
  - `notarize.sh`: `notarytool submit --wait`, staple, validate, then `spctl` on the app inside the mounted DMG.
  - `make-appcast.sh`: Sparkle's `generate_appcast`, with the key from the keychain or `CE_ED_KEY_FILE` and
    `CE_DOWNLOAD_URL_PREFIX`. It fails if the appcast has no EdDSA signature.
  - `dry-run.sh`: the whole pipeline without credentials.
    1. Copies the ad-hoc Release app and sets its `SUPublicEDKey` to a throwaway key made with CryptoKit
       (`scripts/tools/ed25519.swift`), then re-signs it ad-hoc.
    2. Builds the DMG and the appcast.
    3. Checks `sparkle:version`, `minimumSystemVersion` (26.0), the enclosure URL and length, and verifies the
       enclosure's EdDSA signature against the public key with CryptoKit.
  - `project.yml`:
    - The `CEFeedURL` Info.plist key comes from a new `CE_FEED_URL` build setting. It is empty for ad-hoc builds,
      so they have no updater and make no network requests.
    - The Distribution configuration takes `SPARKLE_PUBLIC_ED_KEY` from `CE_SPARKLE_PUBLIC_ED_KEY` (a
      placeholder until a release key exists). Ad-hoc builds keep the Phase 0 test key.
    - `SUEnableAutomaticChecks: false` was removed, so Sparkle asks on the second launch (PLAN 4 opt-in).
    - `NSHumanReadableCopyright` points to the acknowledgements.
- **README.md:** what the app is, its status, how to build and test, the scripts, the layout, and the license
  status.
- **Perf gate** (`scripts/perf-gate.sh`, evaluator `scripts/tools/perf_gate.py`, tested by
  `scripts/tools/test_perf_gate.py` from `scripts/test.sh`). It runs every measurement script on the sandboxed
  Release build, the hot-exit harness and the EditorCore benchmarks. It then judges the 22 rows of the PLAN 7
  table, plus the Phase 8 per-window budget, and writes `docs/perf-results.md`. A budget with no data counts as a
  failure. New measurements for budgets that had none:
  - **30 restored tabs** (`scripts/measure-restore.sh`, `Bench+Session.swift`, fixture `Fixtures/restore-30/`
    with 30 files of 32 KB to 2 MB, from `gen-fixtures.sh`):
    1. One launch (`--bench-session-make 30`) receives the 30 files by Apple Event, so each gets a
       security-scoped bookmark, then writes its own session (`CleanerEdit-perf`) and quits.
    2. Each following launch (`--bench-session-restore`) restores that session. It reports process start to
       the first presented frame, the tabs (loaded and not) and the settled footprint.
  - **Idle** (`--bench-idle S`): after all files are measured, the process's CPU time (`getrusage`) and the
    frames encoded (`EditorView.framesEncoded`, new) over S seconds without input.
  - `WindowManager.onFirstFrame` now passes the present time; `AppDelegate.firstFrameTime` keeps it.
- **Soak test** (`scripts/soak.sh [seconds=28800] [out] [sample=60] [tolerance=3]`, `Bench+Soak.swift`; verdict
  by EditorCore `FootprintTrend`).
  - It runs on the sandboxed Release build with autosave on, in its own session (`CleanerEdit-soak`), with eight
    files: the 1 GB log, the 1 MB Markdown file, the 100 MB minified JS, and 512 KB / 2 MB sources and logs.
  - Each cycle:
    1. switches to the next tab;
    2. types 40 characters and a newline at a random line (about 30 per second, one frame each), then deletes
       10;
    3. scrolls 120 frames;
    4. runs a parallel literal count and a regex search;
    5. undoes back to the saved text.
    On every second visit to a Markdown tab, it also opens the preview, edits once, and closes the preview.
  - Footprint samples are taken only at the end of a round of tabs, so the same tab is active each time. Each
    sample follows the memory-pressure purge and `malloc_zone_pressure_relief`.
  - `FootprintTrend` ignores warm-up (10% of the run). It judges two numbers against the tolerance: the
    median of the last quarter minus the median of the first quarter, and the least-squares slope projected over
    the run. It needs at least 4 samples. malloc bytes in use are reported alongside.
- **Memory pressure:** `AppDelegate.purgeCaches` now also calls `malloc_zone_pressure_relief` after dropping the
  caches. On macOS 26.7 it releases nothing (see the next items and Soak); it is kept because it is harmless and
  other allocators honor it.
- **Space-efficient malloc** (added at gate attempt 2; `LSEnvironment` in `project.yml`, `MallocSpaceEfficient=1`).
  macOS 26's default allocator keeps about half of all freed memory dirty, and `malloc_zone_pressure_relief` returns
  0 bytes. A C test on this machine: 200 MB of 400-byte blocks, all freed, leaves 111 MB in the footprint; the same
  with 64 B to 30 KB blocks leaves 40–60%. The memory-event SPI and the other `Malloc*` knobs tried changed nothing.
  With `MallocSpaceEfficient=1` the same test leaves 5.6 MB. So the app's footprint was the high-water mark of past
  work: the soak sampled 280–330 MB with 44 MB in use (see Soak).
  - LaunchServices sets `LSEnvironment` for Finder, Dock and `open` launches (checked: `ps -E` on an app launched
    with `open` shows the variable). Scripts that run the binary directly (`measure*.sh`, `soak.sh`,
    `hotexit-harness.sh`, `spikes.sh`, `truncate-test.sh`) export it themselves, so measurements match real
    launches; `MallocSpaceEfficient=0 scripts/measure.sh` compares. The bench `config` event reports the mode.
  - Cost: scroll frame CPU p95 is about 0.1–0.2 ms higher (two A/B runs each of `scripts/measure.sh`: log
    2.13/2.24 → 2.33/2.30 ms, minified 3.60/3.59 → 3.68/3.79 ms). That budget fails either way (see Measurements).
- **Syntax trees in their own malloc zones** (added at the gate; EditorCore target `CTreeSitterZone`, `TreeZone` in
  `Highlighter.swift`). `malloc_zone_pressure_relief` turned out not to return the pages of dropped trees: in the
  soak, a zone holding only tree-sitter memory kept 146 MB dirty with 79 KB allocated. Now each family of trees
  that share nodes (a tree, its edited copies and its incremental reparses) allocates in its own zone, which is
  destroyed with the last tree of the family, so dropping a tab's tree returns all its pages at once.
  - tree-sitter's allocator (`ts_set_allocator`) allocates in the zone entered on the calling thread, else in the
    default zone (grammars, queries, query cursors); frees and reallocs go to the zone that owns the pointer.
  - A fresh parse starts a zone; an incremental parse uses the old tree's. Markdown inline trees (parsed with
    ranges, small, reparsed while scrolling) stay in the default zone.
  - Parse speed is unchanged: 10 MB sources parse in 1301 / 786 / 920 ms (Swift / C / JS) against 1309 / 814 /
    927 ms for `ts_parser_parse_string` in the default zone in the same run (`HighlightPerfTests`).
- **`--session-reset`** works for any named session (`--session-name`) in a mode that uses one: the harness, and
  now the restore and soak benches. It never applies to the user's own session.
- `scripts/build.sh` fails if the built app is not sandboxed.

### Tests

- EditorCore:
  - `TextWindowTests.linesForAccessibility` and `linesWithoutNewline`;
  - `HighlighterTests.testTreesLiveInTheirOwnZone`: a tree is in a "tree-sitter" zone, its reparse shares the
    zone, the zone outlives the first tree while the reparse uses it, and a fresh parse gets another zone;
  - `FootprintTrendTests` (5 tests): flat with noise, a steady leak, warm-up ignored, a late ramp caught by the
    medians, too few samples.
- App `ReleaseTests` (9 tests):
  - document types, plus no feed URL and no `SUEnableAutomaticChecks` in ad-hoc builds, and
    `LSEnvironment` sets `MallocSpaceEfficient` (gate attempt 2);
  - the privacy manifest's contents;
  - every acknowledged component;
  - the open-in-new-window setting with Option;
  - the Settings panes changing settings, with windows and panes following each other;
  - text-area lines, composed characters, selection, editing and undo;
  - setting the accessibility value rewrites only the changed span (bytes shown as U+FFFD elsewhere stay);
  - the sliding window in a 20,000-line document;
  - tab bar elements: labels, selection, press, equality, and the Close Tab action.
- `scripts/tools/test_perf_gate.py` (4 tests): all budgets pass; misses and missing data fail; idle frames fail;
  the benchmark log is parsed.

## Exit criterion status

| Item (task and PLAN 8 Phase 9) | Status |
|---|---|
| Full test suite runs | **PASS** (gate attempt 2, from a clean `build/` and package `.build/`, before and after its change): `scripts/test.sh`. EditorCore 142 Swift Testing + 10 XCTest; SessionCore 23; MarkdownCore 10; perf-gate evaluator 4; app 112 (110 unit including 9 `ReleaseTests`, plus 2 `RenderPerfTests`). 0 failures. The 16 EditorCore benchmarks are skipped unless `EDITORCORE_PERF=1` (`scripts/test.sh --perf`, and the perf gate runs them). |
| Perf gate runs, results in `docs/perf-results.md` (pass/fail per budget) | **Runs: yes. Gate: FAIL**, 18 of 23 budgets pass (gate attempt 2, final code). The five misses were all seen in earlier phases. Per PLAN 3.12, a missed budget blocks the release. |
| 15-minute soak shows flat footprint | **PASS** (gate attempt 2, with space-efficient malloc): `scripts/soak.sh 900 build/soak-15m.jsonl 30`: 916 s, 256 cycles, footprint 49.2–49.8 MB in all 16 samples after the files opened, verdict "flat": true (growth −0.2 MB, projected −0.1 MB, tolerance 3 MB); `soak.sh` exits 0. Before that change the same command failed at the gate (280–330 MB). See Soak. |
| Release build produces an ad-hoc signed, sandboxed app | **PASS** (re-checked at gate attempt 2): `scripts/build.sh` (Release): `Signature=adhoc`, flags `adhoc,runtime`, entitlements as in PLAN 4 plus the ad-hoc `disable-library-validation` (Phase 0 deviation), `LSEnvironment` present. `build.sh` fails without the sandbox entitlement. `scripts/release/dry-run.sh` packs it into a DMG (5.8 MB) and signs and verifies an appcast. |
| RELEASE.md lists remaining human steps | **Done**: `docs/RELEASE.md`. |
| VoiceOver can read, navigate and edit | Implemented and unit-tested at the API level; the VoiceOver session itself is a manual check. |
| Notarized DMG installs on a clean macOS 26 machine and updates N → N+1 via Sparkle | Not possible here: there are no credentials. The pipeline is scripted and dry-run; RELEASE.md steps 2–8. |
| Full budget table and 8-hour soak pass | The budget table fails (5 rows in the recorded run). The 8-hour soak was not run (task scope: the 15-minute version); `scripts/soak.sh` defaults to 8 h. |
| Public repo | Not done: there is no remote, and the license is not confirmed (RELEASE.md setup steps 1 and 6). |

## Measurements vs budgets

MacBook Air M3 (Mac15,13), macOS 26.7.3, Release build, sandboxed. **The screen was locked** for every run, so
`Bench` rendered offscreen and frame times are GPU completion, not present-to-present. The full table is
`docs/perf-results.md`; the raw files are in `build/perf-gate/`, which is not committed.

The numbers below are from gate attempt 2's run on the final code (space-efficient malloc). The previous run
(gate attempt 1, before that change) had 16 of 23 passing; its numbers are in the Notes column where they differ in
result or matter for comparison. Both runs are on the same machine with the screen locked; frame and CPU times
varied between sessions by more than the malloc change (see the A/B under Space-efficient malloc).

| Budget | Measured | Result | Notes |
|---|---|---|---|
| Cold start, empty session < 120 ms | median 192 ms (359, 183, 201, 171) | **FAIL** | A miss since Phase 0 (attempt 1: median 196). The first launch after a rebuild is the slow one. |
| Cold start, 30 restored tabs < 200 ms | median 218 ms (220, 218, 213) | **FAIL** | Attempt 1: 243. Most of it is the same launch cost as the empty start. |
| Open 1 GB to first paint < 100 ms | 96.6 ms | PASS | Close to the budget, as in Phase 3 (59–121 ms); attempt 1 had a 247 ms outlier (re-runs 92.9 and 72.2). |
| 1 GB line index < 1 s | 314 ms | PASS | |
| Jump in 1 GB < 16 ms | max 5.26 ms | PASS | |
| Scrolling, no frame over 8.3 ms | 1 frame of 9.31 ms (`utf16le-256m.txt`); all other files max ≤ 7.8 ms | **FAIL** | Offscreen GPU-completion time; single outliers, in a different file each run. |
| Keystroke p99 < 8 ms | worst 3.67 ms (`markdown-1m.md`, preview on) | PASS | All 9 files; highlighted 10 MB sources 0.58–0.81 ms. |
| Literal search next < 50 ms | 0.54 ms | PASS | |
| Literal search all, 1 GB < 1.5 s | 25.5 ms | PASS | Parallel count, warm cache. |
| Regex all, 1 GB < 2 s | 62.1 ms | PASS | |
| Folder tree shown < 100 ms | 80.8 ms | PASS | |
| Folder index 100k < 2 s | 748 ms | PASS | |
| Find in files 1 GB / 50k files < 2 s | 24.4 s in the app; EditorCore benchmark 1.66 s | **FAIL** | Same cause as Phase 5: Microsoft Defender scans each file the app process opens. The core benchmark passes. |
| Memory, empty window < 35 MB | 31.5 MB | PASS | Attempt 1: 37.3 MB (fail). The space-efficient allocator returns launch-time garbage. |
| Memory, 1 GB file < 80 MB | 46.6 MB | PASS | Attempt 1: 51.0. |
| Memory, 30 restored tabs < 60 MB | 29.1–29.2 MB | PASS | Attempt 1: 45.7–45.8. |
| Memory, 100k folder indexed < 20 MB above baseline | 6.5 MB | PASS | Attempt 1: 13.2. |
| Minimap < 5 MB, scroll budget | −4.1 MB (shown as "+-4.1"), max frame 5.92 ms | PASS | The footprint with the minimap on was lower than before it, so the extra is within noise. |
| Idle: 0% CPU, no frames | 0.01% CPU, 0 frames in 10.5 s | PASS | Threshold < 0.05%, which shows as 0.0% in Activity Monitor. |
| Scroll frame CPU < 2 ms (p95) | worst p95 3.73 ms (`minified-100m.js`), others 2.02–2.36 | **FAIL** | Attempt 1: 2.75 worst, others 1.64–2.02. A/B in this session without the malloc change: 3.60 worst, others 1.94–2.24, so most of the difference is the session, about 0.1–0.2 ms the allocator. Glyph lookups in long lines. |
| Autosave main thread ≤ 1 ms | max 0.70 ms over 38 commits (5 harness runs) | PASS | |
| Bundle < 20 MB | 14.66 MB | PASS | |
| Extra empty window < 15 MB (Phase 8) | max +9.7 MB | PASS | Offscreen, same caveat as Phase 8. |

### Soak (15 minutes)

`scripts/soak.sh 900 build/soak-15m.jsonl 30`. The sample interval is 30 s, but samples are taken at the end of
a round of tabs, which in practice is every ~57 s. Warm-up is 90 s.
Raw output goes to `build/` (not committed); the gate's clean build removed the phase's files.

- **Run 1** (before the explicit malloc relief at the purge):
  - 908 s, 256 cycles, 13,056 keystrokes, 512 searches, 32 preview open/close pairs.
  - **malloc in use: 43.6 → 44.0 MB** (growth +0.1 MB, slope +0.3 MB/h).
  - **Footprint: 24 MB before the files, then 85, 239, 260, 285 (max), …, 221, 208, 187, 170, 159 MB.**
    Verdict "flat" (growth −74 MB, slope −399 MB/h), but only because the footprint fell.
  - `footprint` while it ran showed `MALLOC_SMALL` at 203 MB dirty against 44 MB in use. That is freed memory,
    mostly from the syntax trees dropped by the purge and rebuilt each round, that malloc had not returned. The
    footprint tracks malloc's free pages and compression, not leaks.
- **Run 2** (the phase's final build, with the relief):
  - 901 s, 256 cycles, the same work as run 1.
  - **malloc in use: 43.6 → 44.0 MB** again (growth +0.1 MB, slope +0.46 MB/h).
  - **Footprint: 85, 95, 95, 89 MB, then a step to 300 MB at about 4.5 min, flat at 300–301 MB for 7 samples,
    then 258, 258, 258, 266 MB.**
  - Verdict **"flat": false** (growth +163 MB, projected +143 MB, tolerance 3 MB). `soak.sh` exits 1.
- **Reading (phase).** malloc in use was flat; the footprint stepped up once to a high-water mark of free
  `MALLOC_SMALL` pages that malloc kept, then plateaued or fell.
- **Gate re-verification** (same command; `footprint` and `vmmap -summary` of the app every 15 s alongside):
  - **Run 3** (branch as handed to the gate): 912 s, 248 cycles, 12,648 keystrokes, 496 searches, 31 previews.
    malloc in use 43.6 → 44.0 MB. Footprint 24.5, 84, 231, 298 (max), 255, … 145, 139, 139, 132 MB: verdict
    "flat": true (growth −116 MB), only because it fell, as in run 1. `vmmap` mid-cycle: the default zone had
    258 MB resident for 122 MB allocated (55% fragmentation). The syntax trees of the five highlighted tabs are
    about 160 MB of malloc together (1 MB Markdown alone 72 MB), and the purge drops and rebuilds them each round.
  - **Run 4** (tree-sitter in one shared zone, an intermediate step, not committed): no step to 300 MB, but
    236 MB near the end; verdict false. `vmmap` showed why one zone is not enough: after the purge that zone held
    79 KB in 296 allocations (grammars and cursors) and still had 146 MB dirty. `malloc_zone_pressure_relief`
    does not return those pages, so the zones must be destroyed instead.
  - **Run 5** (final code, a zone per tree family): 911 s, the same work. malloc in use 43.8 → 43.9 MB (+0.1).
    Footprint by sample time (s): 63: 119.2, 122: 58.7, 180: 157.9, 238: 148.2, 296: 152.6, 355: 154.3,
    413: 154.5, 472: 157.3, 530: 156.9, 589: 157.7, 647: 156.5, 705: 155.8, 764: 155.3, 822: 155.5, 880: 155.6,
    911: 180.0 MB. Verdict **"flat": false**: growth +7.4 MB (last-quarter median minus first-quarter median),
    projected +43 MB from the slope that the final sample drives, tolerance 3 MB. `soak.sh` exits 1.
  - After each purge the tree zones are gone (none in `vmmap`), so trees no longer leave pages behind.
  - What remains in the footprint at a sample (about 155 MB):
    - 44 MB malloc in use;
    - 53 MB "owned physical footprint (graphics)", which is present in most samples and absent in some (the
      58.7 MB one). Probably the offscreen render target the bench draws into while the screen is locked;
    - 50–60 MB of free pages in the default zone (`MALLOC_SMALL` dirty 120–146 MB mid-cycle).
  - The final sample's +24 MB step (155.6 → 180) is in `MALLOC_SMALL`, so in the default zone. It was not traced.
- **Gate attempt 1's reading** (superseded below): the footprint looked steadier with the tree zones (148–158 MB
  for 12 minutes in run 5), but the verdict was still false.
- **Gate attempt 2** (independent re-run; soak samples now also report malloc statistics per zone, `zones`):
  - **Run 6** (branch as handed to attempt 2, clean build): 907 s, 256 cycles. malloc in use 43.7 → 44.0 MB.
    Footprint 24.5, 119.5, 55.3, 325.4, 327.6 (max), 290.3, 270.3, 222.2, 220.6, 221.2, 181.4, 280.4, 304.2,
    288.2, 283.1, 281.4, 281.4 MB. Verdict **"flat": false** (growth −44 MB, projected +63 MB). So run 5's
    148–158 MB plateau did not hold.
  - `footprint` every 15 s alongside: `MALLOC_SMALL` was 29–296 MB dirty plus 2–275 MB reclaimable, about 300 MB
    in all, at every point, with 44 MB in use. Two short runs with the zone statistics: at every sample there was
    no tree-sitter zone left (the zones work), and the default zone had 43.7 MB in use. The footprint was the
    allocator keeping freed pages dirty (see Space-efficient malloc). The 53 MB of graphics memory is not
    explained by this, but it is not in the final run's samples.
  - **Run 7** (5 minutes, `MallocSpaceEfficient=1` in the environment): samples 39.6–40.9 MB after warm-up,
    flat: true.
  - **Run 8** (final code, `scripts/soak.sh 900 build/soak-15m.jsonl 30`; the script exports the variable):
    916 s, 256 cycles, 13,056 keystrokes, 512 searches, 32 preview open/close pairs. malloc in use 42.3 → 42.6 MB.
    Footprint by sample time (s): 2.6: 15.7 (before the files), 60: 49.8, 118: 49.7, 175: 49.6, 232: 49.2,
    289: 49.4, 346: 49.4, 403: 49.4, 460: 49.5, 517: 49.5, 574: 49.4, 631: 49.4, 688: 49.5, 745: 49.4, 802: 49.3,
    859: 49.4, 916: 49.4 MB. Verdict **"flat": true**: growth −0.2 MB, projected −0.1 MB, tolerance 3 MB.
    `soak.sh` exits 0.
- **Result.** The exit criterion "15-minute soak shows flat footprint" is **met** (run 8). No leak in any run:
  malloc in use is flat to 0.1–0.3 MB. The 8-hour soak is still a release-gate step (RELEASE.md).

## Deviations from PLAN

- **Settings in AppKit, not SwiftUI.** PLAN 3.10 allows SwiftUI for Settings, but linking SwiftUI loads it at
  every launch, which costs cold start, already over budget. The four panes are small stack views.
- **The minimap setting is global.** View › Show Minimap now changes the setting for all windows; before, it
  toggled only the current window and saved the default. One setting with two controls that disagree would be
  confusing.
- **Open in new window** is a setting with Option as the inverse, not a separate per-open choice. ⌥⌘O keeps
  always opening a new window.
- **Malloc in space-efficient mode** (gate attempt 2; not in PLAN). PLAN 3.12 puts low RAM and speed first; on
  macOS 26 the default allocator traded the first for the second by keeping half of the freed memory dirty with no
  way to release it (see Space-efficient malloc). `LSEnvironment` is the only switch found that a sandboxed app can
  set: it applies only to launches through LaunchServices, so scripts that exec the binary set the variable too.
  The cost is about 0.1–0.2 ms of scroll CPU p95.
- **No disk-space required-reason API.** PLAN 4 lists "disk space" for the privacy manifest. The only use was the
  Phase 0 spike's same-volume check, which now uses `st_dev`. Showing session storage in Settings (a PLAN 9
  risk mitigation) was not built, so nothing needs the disk-space API.
- **Soak sampling:**
  - The 10 MB source fixtures are left out. Their syntax trees are 257–427 MB of malloc (Phase 6). When dropped,
    that memory returns to malloc but not to the system, so the footprint would measure malloc's high-water mark. (Written before the tree zones, which now return such memory; the fixtures were
    not added back at the gate.)
  - Samples follow the memory-pressure purge, so what is measured is what is not a cache. This also drops and
    rebuilds every inactive tab's tree once per sample, which exercises the drop path (PLAN 3.12) that the
    30-second inactivity timer would not reach in a cycle this fast.
- **Accessibility value is the sliding window** (as PLAN 3.5 and 3.6 planned). The PLAN 9 risk fallback, a UTF-16
  count in the piece tree, was not needed for the API-level tests. Whether VoiceOver is comfortable with it still
  needs a person.
- **Tab bar keyboard focus:** tabs are exposed to VoiceOver and switch with ⌘⇧] and ⌘⇧[, but the bar itself
  takes no keyboard focus under Full Keyboard Access.
- **Increase Contrast and Reduce Motion:** no app-specific handling was added. The bars use system materials,
  which follow Reduce Transparency and Increase Contrast. The only animation is the caret blink, which macOS text
  views also keep under Reduce Motion. Listed under manual checks.

## Deferred

- The five missed budgets above. PLAN 3.12 says a missed budget blocks the release, so these block it. The
  candidates were noted in earlier phases:
  - cold start: launch-path work before the first frame, and dyld/Sparkle linkage;
  - scroll CPU p95 in long lines: glyph lookups in `makeQuads` (the space-efficient allocator adds about
    0.1–0.2 ms; fewer allocations per frame would recover it);
  - find in files: re-measure on a machine without endpoint scanning;
  - scroll frame outlier: re-measure on an unlocked screen.
- The perf gate on the reference machine (base MacBook Air) with the screen unlocked, and the 8-hour soak.
- Whether a future macOS makes `malloc_zone_pressure_relief` work again or changes the space-efficient mode:
  the soak catches either (8-hour soak in the release gate).
- The 53 MB of graphics memory seen in attempt 1's samples (not present in the final soak run).
- Syntax-tree memory for files near the 20 MB highlight limit (Phase 6 deferred). It dominates the footprint
  whenever such a file is open.
- Session storage shown in Settings, and a warning past a cap (PLAN 9 risks).
- Settings for theme colors (Phase 6 deferred) and gitignore on/off (Phase 5 deferred).
- Keyboard focus for the tab bar under Full Keyboard Access.
- Public repository, LICENSE, Developer ID signing, notarization, appcast hosting: human steps in RELEASE.md.

## Manual checks (not done; need a person)

1. VoiceOver in the editor:
   - It reads the current line and moves by character, word and line.
   - It announces selections, and typing works with VoiceOver on.
   - Far in a large file (after ⌘↓), it still reads the text around the caret.
2. VoiceOver on the tab bar: each tab is read as "tab", with "edited" when unsaved. VO-Space selects a tab; the
   Actions rotor has Close Tab.
3. Settings:
   - The window looks right in light and dark mode.
   - The minimap checkbox and View › Show Minimap stay in step across windows.
   - The exclude list applies to the next folder opened.
   - Open in New Window with and without Option, from Finder, the Dock and the Open panel.
4. Increase Contrast, Reduce Transparency, Reduce Motion, Full Keyboard Access (Settings and command palette).
5. Japanese IME, the emoji picker, press-and-hold accents and dictation (carried over from Phase 0).
6. `scripts/perf-gate.sh` with the screen unlocked on the reference machine; `scripts/soak.sh` for 8 hours.
7. Launch from Finder and from the Dock, and after a Sparkle update's relaunch: `ps -wwE -p <pid>` shows
   `MallocSpaceEfficient=1` (checked here only for `open`).
8. RELEASE.md steps 2–8 with real credentials:
   - Developer ID signing, notarization and stapling of the DMG;
   - installing on a clean macOS 26 machine;
   - Sparkle's opt-in prompt on the second launch;
   - an update from N to N+1 through the sandboxed installer.
