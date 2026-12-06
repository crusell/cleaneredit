# Phase 0 — Foundation and spikes

Branch `phase-0-foundation`. PLAN section 8, Phase 0. Measurements: `docs/phase0-results.md`.

## What exists

- **EditorCore** (`Packages/EditorCore`, no AppKit, `swift test`): persistent piece tree over mmap with cached byte
  and newline totals (`PieceTree.swift`), mmap / small-file read (`ByteStorage.swift`, 8 MB threshold), parallel
  per-64 KB-chunk line index (`LineIndex.swift`), SIMD newline counting and UTF-8 helpers (`Bytes.swift`), edit
  buffer with caret/selection and grapheme-aware moves (`Editing.swift`), UTF-16 sliding window for IME and
  accessibility (`TextWindow.swift`), PCRE2 wrapper with JIT and match/depth limits (`Regex.swift`), `clonefile`
  and `phys_footprint` (`System.swift`).
- **App** (`App/Sources`, AppKit, no storyboard): custom `NSView` on a `CAMetalLayer` (`EditorView*.swift`), Core Text
  shaping with an LRU cache and long-line segmentation (`LineShaper.swift`), R8 + RGBA glyph atlas (`GlyphAtlas.swift`),
  instanced quad renderer (`Renderer.swift`, `Shaders.swift`), `NSTextInputClient` and `doCommand(by:)`
  (`EditorView+Input.swift`), NSAccessibility text area (`EditorView+Accessibility.swift`), document that clones
  large files into the container (`Document.swift`), memory-pressure handler, Sparkle wiring (`Updater.swift`),
  bench and spike runners (`Bench.swift`, `Spikes.swift`), signposts (`Perf.swift`).
- **Vendor**: PCRE2 10.49 + sljit, pinned, 8-bit only, with licenses (`Vendor/pcre2/README.md`). Upstream has no
  SwiftPM manifest, so it is vendored per the project rules. Sparkle 2.10.1 via SwiftPM from sparkle-project.
- **Scripts**: `build.sh` (XcodeGen + Release build + `codesign --verify`), `test.sh` (`swift test` + app unit/perf
  tests; `--perf` adds EditorCore release benchmarks), `gen-fixtures.sh` (1 GB log, 500 MB single-line JSON into
  gitignored `Fixtures/`), `measure.sh` (sandboxed bench, JSON lines + `footprint`), `spikes.sh` (sandbox spikes).

This is a prototype: one window per opened file, no tabs, no save. Phase 1 builds the real shell.

## Exit criterion status

| PLAN Phase 0 item | Status |
|---|---|
| Builds and tests pass from clean | PASS (`scripts/build.sh`, `scripts/test.sh`) |
| App launches sandboxed, opens, renders and scrolls 1 GB and 500 MB single-line fixtures | PASS (bench and a normal `open -a` launch; clones live in the container) |
| 1 GB and 500 MB files paint in < 100 ms | 500 MB PASS (~70 ms); 1 GB FAIL (~118 ms warm) |
| Scroll with no frame over 8.3 ms | CPU frame time PASS (max < 6 ms); on-screen present timing NOT MEASURED (screen locked; offscreen GPU completion had 1–75 frames over 8.3 ms) |
| Footprint with both files open within memory budgets | FAIL: 1 GB open after scrolling 108 MB vs 80 MB budget. Empty window 34 MB PASS |
| Clone into container under sandbox | PASS |
| Bookmark restore (file and folder) under sandbox | PASS |
| PCRE2 JIT under sandbox + hardened runtime | PASS |
| Sparkle update in a sandboxed build | Appcast check PASS; download/install NOT TESTED (needs signed archive) |
| Japanese IME, emoji picker | MANUAL (simulated composition covered by `testMarkedTextCompositionLikeJapaneseIME`) |
| VoiceOver reads and navigates lines | MANUAL (`testAccessibilityLines` covers the API surface only) |
| Notarized build | MANUAL / blocked: no Developer ID credentials |

Budget misses (1 GB first paint, 1 GB footprint, cold start, scroll-frame CPU p95/max) are recorded, not fixed, in
Phase 0; PLAN makes them release blockers, and Phase 3 owns the large-file budgets.

## Deviations from PLAN

- **Ad-hoc entitlements add `com.apple.security.cs.disable-library-validation`** (`App/CleanerEdit-AdHoc.entitlements`).
  An ad-hoc-signed app has no Team ID, so the hardened runtime refuses to load the separately signed
  `Sparkle.framework`. The shipping entitlements (`App/CleanerEdit.entitlements`, used by the Distribution
  configuration) match PLAN section 4 exactly.
- **Debug turns the hardened runtime off** so hosted unit tests can inject the test bundle (same Team ID issue).
  Release, used by `measure.sh` and `spikes.sh`, keeps it on.
- **Long-line segments are 4 KB** (`EditorView.segmentBytes`), smaller than the 16 KB PLAN 3.4 uses as the
  segmentation threshold; it keeps per-frame shaping small in the 500 MB single-line file.
- **Shaders were compiled at runtime** (`MTLDevice.makeLibrary(source:)` from a Swift string) because Xcode 27's
  Metal Toolchain was not installed. *Resolved in Phase 1:* the toolchain is installed, `App/Sources/Shaders.metal`
  is compiled by Xcode into `default.metallib` and loaded with `makeDefaultLibrary()`.
- **Bench runs offscreen when the screen is locked** (no composition, no present timestamps). Frame metric is then GPU
  completion time; `--offscreen` forces it.
- **Sparkle spike stops at "update found"**: the test appcast's enclosure is a placeholder. A real update needs an
  EdDSA-signed archive from `generate_keys`/`sign_update`; `SPARKLE_PUBLIC_ED_KEY` in `project.yml` is a test key.

## Signing

Debug and Release: ad-hoc ("Sign to Run Locally"), `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` in Release so no
`get-task-allow`. The `Distribution` configuration is prepared for Developer ID: set `CE_TEAM_ID`, build with
`-configuration Distribution`, then `notarytool submit --wait` and `stapler staple`. Not run: no credentials.

## Manual checks (not claimed)

1. Japanese IME (Kotoeri romaji input, candidate window placement, commit, reconversion) in the editor view.
2. Emoji & Symbols picker (Ctrl-Cmd-Space) inserts into the editor; press-and-hold accents.
3. VoiceOver: reads the current line, moves by line and character, announces selection changes.
4. Re-run `scripts/measure.sh` with the screen **unlocked** so frames are presented and the scroll item is judged by
   present timing; also re-check footprint with the on-screen layer instead of the offscreen target.
5. Developer ID signing, notarization, stapling, and launch on a clean macOS 26 machine.
6. End-to-end Sparkle update (download, install, relaunch) with a signed archive.
