# Phase 3 — Large-file hardening

Branch `phase-3-large-files`. PLAN section 8, Phase 3 (with 3.2, 3.3, 3.4, 3.9, 5 large tier, 7).

## What was built

- **Truncation safety** (PLAN 3.2):
  - **CMapGuard** is a new C target in the EditorCore package. It installs a SIGBUS/SIGSEGV handler that chains to
    any previous handler.
    - Every mapped original is registered with it.
    - A fault inside a registered range maps an anonymous zero page over the missing page and counts the fault
      (`ByteSource.faultCount`).
    - If the same page faults 16 times in a row, the guard passes the signal to the default action. A write into a
      read-only mapping still crashes (there is a fork test for this).
  - **Measured behaviour** (probes; recorded in `ByteSource`):
    - **APFS and HFS+:** a `MAP_PRIVATE` mapping keeps the old bytes after another process truncates or rewrites the
      file.
    - **ExFAT with a cold cache:** reading a vanished page raises SIGBUS.
    - **`MAP_SHARED`:** SIGBUS on every file system.
  - **Document:**
    - A source with faults is "damaged". It becomes read-only, the status bar says so, and Save is refused (zeros
      would overwrite the file). Save As still works.
    - Uncloned files are flagged with "Large file (not cloned)".
- **File-backed add buffer** for large documents:
  - Each 4 MB chunk is a `MAP_SHARED` mapping of `buffers/<tab>.<gen>.add`.
  - Typed text is file-backed and survives `kill -9`, so hot exit only has to fsync it.
  - Small documents keep the in-memory buffer.
- **Large-tier journal** (PLAN 5, SessionCore `Journal.swift`):
  - Used for trees of 8 MB or more, in place of a full-text snapshot.
  - `JournalRecord` holds the original file name and length, the add-buffer file name and valid length, the
    piece-list file, and the text length.
  - `PieceList` is a binary format: "CEPL", version, coalesced spans, FNV checksum.
  - The original is, in order of preference:
    - the container clone,
    - the session's own copy,
    - a copy streamed once into `<tab>.<gen>.orig`. This covers uncloned or Untitled-turned-large documents, and
      happens only when the journal first needs it.
  - The add buffer is fsynced if it is file-backed. Otherwise only the new bytes are appended to
    `<tab>.<gen>.add`.
  - `SessionStore`:
    - checks journal files and their lengths at load (otherwise it falls back to `.bak`);
    - deletes unreferenced `.orig`/`.add`/`.pieces`;
    - retires container files (closed tabs, replaced clones) only after a commit in which neither generation
      references them.
  - Restore rebuilds the piece tree from the spans (`PieceTree.init?(original:add:spans:)`) in about 10 ms for the
    1 GB tab. It reuses chunk newline counts where the text is unchanged (`LineIndex.chunkCounts(sameTextAs:)`).
- **Background line index**: already parallel since Phase 1. It is now cancellable inside the pread loop, and
  restored trees schedule it as a pending index.
- **Background transcode with progress** (PLAN 3.9):
  - Non-UTF-8 files of 8 MB or more load off the main thread.
  - Progress is reported per MB, and the status bar shows "Converting from X… N%" from a 10 Hz timer that runs only
    while loading.
  - The load can be cancelled.
  - Reopen with Encoding on a large file is asynchronous and counts as one undo step.
- **Streaming background save** (PLAN 3.2):
  - Large documents are encoded and written off the main thread in about 1 MB batches, with "Saving… N%".
  - Save and Save As are disabled while saving or loading.
  - Edits made during the save keep the document dirty.
  - After a save of UTF-8 without a BOM, the tree is rebased onto a fresh clone of the saved file. Newline counts
    are carried over, and undo/redo/saved references are remapped (`EditBuffer.rebase`), so the old clone can be
    retired.
- **Long lines**: `EditorView.segmentBytes` changed from 4096 to 1024. This brings keystroke p99 in a 500 MB
  single line from about 9 ms to about 2 ms. Caret x (`CTLineGetOffsetForStringIndex`) and reshaping are linear in
  the segment size.
- **Literal search**: `memchr` on the first byte followed by `memcmp`, instead of `memmem`.
  - Probe on the 1 GB log (1.28M matches, mapped and warm): `memmem` 565 ms, `memchr` + `memcmp` 45 ms.
  - EditorCore benchmark (256 MB): count 137 ms → 9 ms.
- **Harness and probes**:
  - `scripts/hotexit-harness.sh … --large Fixtures/log-1g.log` adds a 1 GB APFS clone `big.log` to every run.
    - Before "ready", the driver types "BIG EDIT " in the middle of it.
    - Half the tab switches go to it, with occasional 64 KB pastes.
    - Its state is a span digest plus the added bytes. Verify reports the SHA-256 of the restored text and saves it
      in place.
  - `scripts/truncate-test.sh` runs the sandboxed Release build in `--truncate-probe` mode
    (`TruncationProbe.swift`) on three cases: APFS clone, APFS in place (`--no-clone`), and ExFAT in place (a
    300 MB file on a sparse ExFAT image, remounted cold).
  - Bench gained search (next and all), streaming save and transcode timings. New fixtures: `text-2g.txt`,
    `minified-100m.js`, `utf16le-256m.txt`.
- **Tests**:
  - **EditorCore:** guard with a shared mapping, APFS private mapping keeps the old bytes, a guarded write still
    crashes (fork), file-backed add buffer reopen, span round trips, `chunkCounts(sameTextAs:)`, transcode progress
    and cancel, write progress.
  - **SessionCore:** 6 journal tests.
  - **App** (`LargeFileTests`, 9):
    - journal for a dirty large file
    - Untitled paste writes only deltas
    - a small file grown large writes its original once
    - a closed tab retires its clone
    - uncloned truncation by another process
    - an uncloned original is copied into the journal once
    - background save and rebase
    - edits during a background save stay dirty
    - UTF-16 background transcode

## Exit criterion status

| PLAN Phase 3 item | Status |
|---|---|
| All large-file budgets pass on fixtures | **Partly.** All measured and reported below. On the final build (gate re-verification, 4 runs) these still FAIL: open 1 GB to first paint (86–121 ms, over 100 ms in 2 of 4 runs), scroll frame CPU p95 in `minified-100m.js` (3.3–3.5 ms), one scroll CPU frame over 8.3 ms in `minified-100m.js` (1 of 4 runs), and one autosave capture of 1.006 ms in 1,145. Keystroke p99 now passes in every file, including `minified-100m.js` in the 5-file sequence. |
| Hot-exit test passes with a dirty 1 GB buffer | **PASS.** 100 / 100 runs, seeds 1–100 (`build/hotexit/large-results.jsonl`). After the last code changes: 10 / 10 large (seeds 200–209) and 10 / 10 regular (seeds 300–309). Gate re-verification on the final build: 100 / 100 large runs, seeds 1000–1099 (`build/hotexit/large-gate.jsonl`). |
| Truncating the original from another process does not crash the app | **PASS.** `scripts/truncate-test.sh`, 3 / 3 cases (below). Gate re-verification: 3 / 3 again. |
| Build and tests | PASS from a clean state (`build/` and package `.build/` removed): `scripts/build.sh`, `scripts/test.sh` (73 EditorCore, 19 SessionCore, 47 app unit tests + 2 app perf tests). |

### Truncation (`build/truncate.jsonl`)

| Case | Result |
|---|---|
| APFS clone, 1 GB | No crash, 0 faults. The buffer keeps the original text (1,283,965 "ERROR" matches). Index done, save OK. |
| APFS in place (`--no-clone`), 1 GB | No crash, 0 faults. The private mapping keeps the old bytes. Save OK: it writes the buffer back. |
| ExFAT in place, 300 MB, cold | No crash. 12,455 pages faulted and were zero-filled (13,059 in the gate re-run). The buffer is flagged damaged and read-only, and Save is refused. |

## Measurements vs budgets

Setup:

- MacBook Air M3 (Mac15,13, 16 GB), macOS 26.7.3, Release build, sandboxed.
- **Screen locked**, so rendering is offscreen with the GPU-completion metric, as in Phases 0 and 1.
- The machine had 4.9 GB of swap in use during these runs.
- These runs used the working tree of commit 34df6f6, before the two follow-up commits (cc33456, bee77b2). The
  final build was re-measured at the gate (next section).
- `scripts/measure.sh` was run three times (run 1 / 2 / 3). Files open in sequence, each as a new tab:
  `log-1g.log`, `single-line-500m.json`, `text-2g.txt`, `minified-100m.js`, `utf16le-256m.txt`.

| Metric | Budget | Measured (run 1 / 2 / 3) | Result |
|---|---|---|---|
| Open 1 GB file to first painted frame | < 100 ms | 80.5 / 71.9 / 59.1 ms | PASS |
| Open 2 GB file to first paint | (< 100 ms) | 35.4 / 32.0 / 34.6 ms | PASS |
| 1 GB line index complete | < 1 s | 317 / 313 / 310 ms | PASS |
| 2 GB line index complete | — | 622 / 625 / 626 ms | — |
| Jump to end / middle, 1 GB (index ready) | < 16 ms | 0.81 / 0.79 / 0.84; middle 3.5 / 3.1 / 3.0 ms | PASS |
| Keystroke p99, 1 GB log | < 8 ms | 1.28 / 1.28 / 2.25 ms (max 3.9 / 4.5 / 2.3) | PASS |
| Keystroke p99, 500 MB single line | < 8 ms | 2.13 / 2.03 / 2.08 ms (max 2.6) | **PASS** (Phase 1: 9.5 ms, FAIL) |
| Keystroke p99, 2 GB text | < 8 ms | 1.33 / 1.67 / 1.46 ms | PASS |
| Keystroke p99, 100 MB minified JS (256 KB lines) | < 8 ms | 9.74 / 9.44 / 9.81 ms in the 5-file sequence; 2.53–2.82 ms when opened alone or after one or two of the other files (5 runs) | **FAIL** (note 1) |
| Keystroke p99, 256 MB UTF-16 (5th file) | < 8 ms | 12.1 / 6.5 / 4.6 ms | **FAIL** in 1 of 3 (note 1) |
| Scroll CPU frame time p95, 1 GB | < 2 ms | 2.09 / 2.12 / 2.07 ms (max 4.4 / 4.3 / 4.6) | **FAIL** (marginal; Phase 1: 2.3 ms) |
| Scroll CPU p95, 500 MB line / 2 GB | < 2 ms | 1.93 / 1.92 / 1.84; 2.08 / 2.10 / 2.04 ms | PASS / FAIL (marginal) |
| Scroll, no CPU frame > 8.3 ms, 1 GB / 500 MB / 2 GB | — | 0 frames over in all runs | PASS (CPU; on-screen not measured) |
| Scroll, no CPU frame > 8.3 ms, 100 MB minified / 256 MB UTF-16 | — | minified: 1 / 2 / 1 frames over (max 7.5 / 19.2 / 464.8 ms); UTF-16: 1 / 0 / 0 (max 86.7 ms) | **FAIL** (row added at the gate; omitted before) |
| Scroll CPU p95, 100 MB minified / 256 MB UTF-16 | < 2 ms | 4.10 / 3.99 / 4.05; 2.41 / 2.28 / 2.21 ms | **FAIL** (row added at the gate) |
| Literal search, 1 GB, next match near cursor | < 50 ms | 0.33 / 0.33 / 0.33 ms | PASS |
| Literal search, 1 GB, all matches (1,283,965) | < 1.5 s | 170 / 184 / 161 ms | **PASS** (5.3 s with `memmem` before the change) |
| Literal search, 2 GB, all matches | — | 307 / 304 / 304 ms | — |
| Regex search 1 GB | < 2 s | not measured | Phase 4 (PCRE2) |
| Memory, 1 GB open (after scroll, search, save and 200 keys undone) | < 80 MB | 61.8 / 61.7 / 61.6 MB | PASS |
| Memory, all 5 files open | — | 99.2 / 99.0 / 99.3 MB | — |
| Memory, empty window | < 35 MB | 33.6 / 33.5 / 33.8 MB | PASS |
| Cold start to first frame | < 120 ms | 175 / 335 / 189 ms | **FAIL** (unchanged; not Phase 3 work) |
| Streaming save 1 GB, UTF-8, into the container (encode + write + fsync) | — | 242 / 241 / 252 ms | — |
| Streaming save 256 MB UTF-16 (from 130 MB UTF-8 text) | — | 1435 / 1440 / 1393 ms | — |
| Transcode 256 MB UTF-16 on open, background | — | 1318 / 1145 / 1402 ms (first paint with progress at 100–108 ms) | — |
| App bundle size | < 20 MB | 4.7 MB | PASS |

From the 100-run large hot-exit harness (`large-results.jsonl`, 1,199 commits, an earlier build of this branch):

| Metric | Budget | Measured | Result |
|---|---|---|---|
| Autosave main-thread capture | < 1 ms | p50 0.10, p99 0.75, max 1.47 ms. 10 of 1,199 captures were over 1 ms. | **FAIL** (max) |
| Same, final build (10 + 10 runs, 209 commits) | < 1 ms | large: p99 0.48, max 0.63 ms; regular: p99 0.33, max 0.39 ms | PASS (small sample) |
| Writer per commit (off main) | — | p50 5.9, p99 77 ms. Two commits took 2.6 and 3.7 s (generation 2 of seeds 52 and 78; note 2). | — |
| Restore of the journaled 1 GB tab (activate → loaded) | — | p50 10.4, max 20.8 ms | — |
| Save of the restored dirty 1 GB tab in place | — | p50 278, max 1228 ms | — |
| Typing lost after `kill -9` | ≤ debounce bound | max 9.63 s (continuous runs, 10 s cap), median 0.94 s | PASS (the harness checks the Phase 2 bound) |

Notes:
1. **Keystroke in `minified-100m.js` and the UTF-16 file in the full sequence.**
   - Opened alone, after `text-2g.txt`, after `log-1g.log`, or after `single-line-500m.json` + `text-2g.txt`,
     `minified-100m.js` types at a p99 of 2.5–2.8 ms. As the 4th of 4–5 files it is 9.4–12 ms.
   - Search and save of that file are 2–3× slower in the same position, which points to system state (memory
     pressure: the machine was swapping) more than to a code path.
   - The profile of the slow case shows the same hot path as the fast one: caret x through
     `CTLineGetOffsetForStringIndex` on the 1 KB segment, in `revealCaret`.
   - Not resolved. To retest on a machine that is not swapping. A cached caret-offset table per shaped segment
     would remove most of the cost either way.
   - Not reproduced at the gate: in 4 full-sequence runs of the final build (and 2 of 34df6f6), `minified-100m.js`
     typed at a p99 of 1.5–1.7 ms. This supports the system-state explanation.
2. **Writer outliers.** Two generation-2 commits of 2.6 and 3.7 s, both early in a run (bookmarks created for 14
   files, plus the first journal of the 1 GB tab). They are off the main thread, and no run failed. The cause was
   not isolated.
3. **Open of `minified-100m.js` takes about 500 ms.** That time is `open(2)`, not the app. Microsoft Defender's
   endpoint-security extension scans a new file on its first open: a C probe sees 445–452 ms for the first `open`
   of a fresh 100 MB clone named `.js` or `.txt`, and 0.1 ms after that. The 1 GB and 2 GB fixtures are not delayed
   this way.

### Gate re-verification (final build, bee77b2)

Same machine, from a clean build. `scripts/measure.sh` four times: run 1 with the screen locked, runs 2–4 with the
screen unlocked and `--offscreen` (in on-screen mode with the window not composited, the bench waited for a
present that never came; offscreen keeps the numbers comparable). About 4.6 GB of swap in use.

| Metric | Budget | Measured (run 1 / 2 / 3 / 4) | Result |
|---|---|---|---|
| Open 1 GB file to first paint | < 100 ms | 86.1 / 121.1 / 96.5 / 101.9 ms | **FAIL** in 2 of 4 (noise: 34df6f6 measured 203 / 87 ms in the same conditions) |
| Open 2 GB / 500 MB to first paint | (< 100 ms) | 30–32; 31–40 ms | PASS |
| 1 GB line index complete | < 1 s | 328 / 346 / 314 / 319 ms (2 GB: 622–646) | PASS |
| Jump to end / middle, 1 GB | < 16 ms | 0.51–0.84; 2.35–3.69 ms | PASS |
| Keystroke p99: 1 GB / 500 MB line / 2 GB | < 8 ms | 0.51–0.79 / 1.92–2.18 / 0.58–0.88 ms | PASS |
| Keystroke p99: 100 MB minified / 256 MB UTF-16 (4th, 5th file) | < 8 ms | 1.52–1.63 / 0.43–0.48 ms (max 2.3 / 1.5) | **PASS** (note 1: not reproduced) |
| Scroll CPU p95: 1 GB / 500 MB / 2 GB / UTF-16 | < 2 ms | 1.92–1.97 / 1.62–1.85 / 1.76–1.87 / 1.81–1.94 ms | PASS (1 GB marginal) |
| Scroll CPU p95: 100 MB minified | < 2 ms | 3.45 / 3.32 / 3.29 / 3.28 ms | **FAIL** |
| Scroll, no CPU frame > 8.3 ms | — | 0 over in every file and run, except minified run 4: 1 frame of 11.7 ms | **FAIL** (1 of 4 runs) |
| Literal search 1 GB: next / all (1,283,965) | < 50 ms / < 1.5 s | 0.21–0.30 ms / 149–173 ms (2 GB all: 282–327) | PASS |
| Memory, 1 GB open | < 80 MB | 61.8 / 63.2 / 63.4 / 63.5 MB | PASS |
| Memory, all 5 files open | — | 101.3 / 100.8 / 99.0 / 98.9 MB | — |
| Memory, empty window | < 35 MB | 34.8 / 36.0 / 35.9 / 35.6 MB | **FAIL** in 3 of 4 (not Phase 3 work) |
| Cold start to first frame | < 120 ms | 499 / 437 / 497 / 665 ms | **FAIL** (first launches after a rebuild; not Phase 3 work) |
| Streaming save 1 GB / 256 MB UTF-16 | — | 314–336 / 327–334 ms | — |
| Transcode 256 MB UTF-16 on open | — | 879–964 ms (first paint 94–102 ms) | — |
| App bundle size | < 20 MB | 4.7 MB | PASS |

Large hot-exit harness, 100 runs (seeds 1000–1099, 1,145 commits): 0 failures. Capture on main p50 0.09, p99 0.68,
max 1.006 ms (1 capture over 1 ms: **FAIL**, marginal). Writer p50 5.8, p99 76, max 597 ms. Restore of the 1 GB tab
p50 10.3, max 17.3 ms. Save of it p50 328, max 747 ms. Lost typing max 9.99 s (bound checked by the harness).

## Deviations from PLAN

- **Rebase after save only for UTF-8 without a BOM.** For other encodings the saved bytes are not the buffer's
  bytes, so the tree stays on its old clone (or transcoded file) until the tab is reopened.
- **Uncloned originals are not copied at open.** Cloning can fail across volumes. In that case the original is
  mapped in place (truncation-safe through the guard). It is copied into the session once, streamed, only when a
  journal first needs it. Copying a multi-GB file on open would break the open budget.
- **No progressive line-number fill-in.** The 1 GB index finishes in about 0.3 s and the 2 GB index in about
  0.6 s, which is under budget. Until then the gutter and the scroller use byte fractions (as in Phase 1).
- **Large-tier orphans are not offered through Recover Unsaved Buffers….** A large-tier journal that no manifest
  references is deleted at load, unlike small-tier snapshots, which are kept for 7 days. A half-written journal
  cannot be turned back into text without its manifest.
- **APFS truncation is not detected.** On APFS and HFS+ a private mapping keeps the old bytes, so the buffer keeps
  the text it had and no fault is reported. The change is caught by the normal external-change path (fingerprint
  on activation). On ExFAT, FAT and network volumes the guard zero-fills and marks the document damaged.
- **segmentBytes 1 KB**, where PLAN 3.4 says 16 KB (Phase 1 already used 4 KB). The reason is above.

## Deferred

- Regex search over 1 GB, and parallel literal search (Phase 4, PCRE2). Single-threaded literal search is now
  under budget.
- Scroll frame CPU p95 of about 2.1 ms against a 2 ms budget (glyph lookups in `makeQuads`). Cold start of
  175–335 ms against 120 ms. Both are carried over from Phases 0 and 1.
- The keystroke p99 outlier in the full measurement sequence (note 1). A per-segment caret-offset cache.
- Scroll in `minified-100m.js` (256 KB lines): CPU p95 about 3.3 ms and an occasional frame over 8.3 ms.
- Open 1 GB to first paint is close to the 100 ms budget (59–121 ms over 9 runs). The first frame's CPU time
  (9–56 ms) varies most.
- Autosave capture: 1 of 1,145 captures at 1.006 ms in the gate run.
- Rebase onto the saved file for non-UTF-8 encodings.
- On-screen (unlocked) frame timings. All numbers above are offscreen.

## Signing

Unchanged: ad-hoc, sandboxed, hardened runtime. The harness, the truncation probe and the measurements all ran the
sandboxed Release build. Files are granted by Apple Event (`open -a`), as from Finder.

## Manual checks (not claimed)

1. Open a large file from a USB stick (ExFAT/FAT), then pull the stick or truncate the file. The app must not
   crash, the tab is marked damaged and read-only, and Save As still works.
2. The same on an SMB share, including a server that disconnects.
3. Open a multi-GB UTF-16 or Latin-1 file: the progress shows in the status bar, the window stays responsive, and
   closing the tab while it converts cancels the conversion.
4. Save a 1 GB file to an external disk and watch "Saving… N%". Keep typing during the save: the document stays
   dirty afterwards.
5. Quit (and force-quit) with a dirty 1 GB file and a large Untitled paste, then relaunch: both return quickly and
   the disk use in the container stays proportional to the edits, not to the file size.
6. Measure with the screen unlocked (on-screen frame pacing) and on a machine without swap pressure, especially
   keystroke p99 in `minified-100m.js` (note 1).
7. IME and VoiceOver on long lines after the 1 KB segment change. Carried over from Phases 0 and 1.
8. Notarized build (Distribution signing is prepared, not run).
