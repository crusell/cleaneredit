# Phase 0 results

Measured 2026-12-06 during the Phase 0 gate, by running the harnesses below on a clean build. Numbers are copied from
the harness output; nothing is estimated. Three `scripts/measure.sh` runs are reported as run 1 / run 2 / run 3
(run 1 was the first launch after a clean build).

## Setup

| | |
|---|---|
| Machine | MacBook Air 15" (Mac15,13), Apple M3, 4P+4E cores, 16 GB. Close to the PLAN 7 reference (base Apple silicon MacBook Air) |
| OS / toolchain | macOS 26.7.3 (25G342), Xcode 27.2 (27B52), Swift 6.4.2 |
| Build | Release, ad-hoc signed, hardened runtime, App Sandbox (`App/CleanerEdit-AdHoc.entitlements`) |
| Fixtures | `scripts/gen-fixtures.sh`: `log-1g.log` (1 GiB, 7,768,151 lines), `single-line-500m.json` (500 MiB, no newline) |
| Disk cache | Fixtures warmed with `cat`; the container clone starts cold (APFS clones have their own page cache) |
| Screen | **Locked** during all runs. A locked session is never composited, so the bench renders to an offscreen Metal texture and the frame metric is GPU completion time per frame, not present-to-present intervals (`"renderTarget":"offscreen"` in the output). See "Manual checks" in `docs/phases/phase-0.md` |

Commands:

```
scripts/build.sh && scripts/test.sh
scripts/measure.sh build/measure.jsonl      # app bench, sandboxed, files opened via LaunchServices
scripts/spikes.sh build/spikes.jsonl        # bookmark / clone / PCRE2 JIT / Sparkle appcast, sandboxed
(cd Packages/EditorCore && EDITORCORE_PERF=1 swift test -c release --filter CorePerfTests)
```

## Budgets (PLAN 7) vs measured

| Metric | Budget | Measured (run 1 / 2 / 3) | Result |
|---|---|---|---|
| Open 1 GB file to first painted frame | < 100 ms | 306.5 / 117.9 / 118.7 ms | **FAIL** |
| Open 500 MB single-line file to first painted frame | < 100 ms | 75.5 / 69.2 / 70.8 ms | PASS |
| Of which: document open (clone + map + tree), 1 GB | — | 13.9 / 13.4 / 16.0 ms | — |
| Of which: CPU time of first frame, 1 GB | — | 25.1 ms (run 1) | — |
| 1 GB line index complete | < 1 s | 446 / 321 / 318 ms | PASS |
| 500 MB single-line line index | — | 186 / 162 / 167 ms | — |
| Jump to end, 1 GB, index ready (request to encoded frame) | < 16 ms | 0.66 / 0.79 / 0.69 ms | PASS |
| Jump to middle / start, 1 GB (run 1) | < 16 ms | 3.7 / 3.0 ms | PASS |
| Scroll, 1 GB (600 frames, 60 pt/frame): CPU frame time max | no frame > 8.3 ms | 4.36 / 4.74 / 4.45 ms, 0 frames over | PASS (CPU) |
| Scroll, 1 GB: GPU completion per frame, max (frames > 8.3 ms) | no frame > 8.3 ms | 9.87 (75) / 9.73 (2) / 8.37 (1) ms | **FAIL** (offscreen metric, see note) |
| Scroll, 500 MB single line (600 frames, 2000 pt/frame horizontal): CPU max | no frame > 8.3 ms | 5.95 / 5.17 / 5.41 ms, 0 frames over | PASS (CPU) |
| Scroll, 500 MB single line: GPU completion max (frames > 8.3 ms) | no frame > 8.3 ms | 8.35 (2) / 9.28 (4) / 11.94 (5) ms | **FAIL** (offscreen metric, see note) |
| Scroll frame CPU time (1 GB), p50 / p95 / max, run 1 | < 2 ms | 1.34 / 2.28 / 4.36 ms | **FAIL** (p95 and max) |
| Scroll frame CPU time (500 MB), p50 / p95 / max, run 1 | < 2 ms | 0.31 / 1.97 / 5.95 ms | **FAIL** (max) |
| Memory, empty window (settled after 3 s) | < 35 MB | 34.1 / 34.0 / 34.1 MB | PASS (barely) |
| Memory, 1 GB file open, unedited, after the scroll run | < 80 MB | 107.8 / 107.5 / 107.7 MB | **FAIL** |
| Memory, 1 GB + 500 MB open, after both scroll runs | (no budget) | 135.7 / 152.2 / 152.8 MB | — |
| Memory, 1 GB + 500 MB open via normal launch, no scrolling | (no budget) | 50 MB (`footprint`) | — |
| Cold start to first frame, empty window (process start to frame) | < 120 ms | 542 / 137 / 208 ms | **FAIL** |
| Of which: app-did-finish-launching to first frame | — | 56.1 / 44.9 / 51.1 ms | — |
| App bundle size | < 20 MB | 3.9 MB (no grammars yet) | PASS (so far) |

Notes:

- **GPU frame metric.** With the screen locked the view renders offscreen and the bench records each frame's
  command-buffer submit-to-completion time. That is latency, not a missed vsync: frames are pipelined, and CPU frame
  time never exceeded 6 ms. The over-budget frames cluster (run 1 had 75, later runs 1–5), consistent with GPU clock
  ramp-up. Whether real on-screen scrolling drops frames needs a run with the screen unlocked (present timestamps);
  this is a manual check. Treat the scroll item as **not demonstrated**, not as passed.
- **1 GB first paint.** Document open is ~14 ms and first-frame CPU ~25 ms; the rest (~80 ms in warm runs) is window
  creation and first GPU frame on an offscreen target. Run 1 (306 ms) is the first launch after a build. Over budget
  either way; to be profiled in Phase 3 (large-file hardening).
- **1 GB footprint breakdown** (`footprint`, after scroll, run with 1 GB only): MALLOC_SMALL 28 MB, graphics
  (unmapped, owned) 24 MB of which 14 MB reclaimable, MALLOC_LARGE 16 MB, CoreAnimation 13 MB, IOAccelerator 10 MB
  (4.7 MB reclaimable), CoreImage 8.7 MB. Peak 207 MB during open. Mapped file pages are not counted, as PLAN 3.12
  expects. The offscreen render path allocates its own textures, so the on-screen number may differ.
- **Cold start** is measured from kernel process start to the first frame, with the binary launched directly by the
  script (not LaunchServices) and offscreen rendering. Run 1 includes first-launch costs after a fresh build.

## Sandbox spikes (`scripts/spikes.sh`)

Release build, `"sandboxed":true` (APP_SANDBOX_CONTAINER_ID present) and `"hardenedRuntime":true` (code signing
flags) in both phases.

| Spike | Result | Evidence |
|---|---|---|
| Clone user-selected file into container | PASS | `clonefile` 0.35 ms, same volume, contents and size identical |
| Clone of 1 GB / 500 MB fixtures in the bench | PASS | `"cloned":true`; clones mapped from `~/Library/Containers/org.cleaneredit.CleanerEdit/Data/Library/Application Support/CleanerEdit/buffers/` |
| Security-scoped bookmark, file | PASS | created (892 B); fresh launch: direct access denied, readable after resolve, denied again after stop, not stale |
| Security-scoped bookmark, folder | PASS | created (824 B); fresh launch: same sequence, folder listable after resolve |
| PCRE2 JIT under sandbox + hardened runtime | PASS | `jitCompiled:true`; 508,400 matches in 16 MB in 30.0 ms |
| Sparkle 2 appcast check, sandboxed | PASS (check only) | updater started, local test appcast fetched once, update 9.9.9 found |
| Sparkle update download + install | NOT TESTED | needs an EdDSA-signed archive and Developer ID signing; manual / later phase |

## EditorCore benchmarks (release, in-memory 256 MB of 80-byte lines)

| Benchmark | Mean of 5 |
|---|---|
| `countNewlines` (SIMD), 256 MB | 4.6 ms |
| `memchr` loop baseline, 256 MB | 21.6 ms |
| Parallel line index (`LineIndex.build`), 256 MB | 3.2 ms |
| 10,000 random inserts/deletes + line lookups on a 256 MB tree | 44.0 ms |
| PCRE2 JIT `a{5}\nb` first match over 256 MB (no match) | 27.5 ms |

The buffer is hot in memory here, so these are upper bounds on throughput, not file-backed numbers (the app's 1 GB
line index over a cold clone took 318–446 ms).
