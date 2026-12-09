<p align="center"><img src="design/icon/preview.png" width="160" alt="CleanerEdit icon"></p>

# CleanerEdit

A lean, fast plain-text and Markdown editor for macOS 26+, written in Swift. It aims to start instantly, stay
responsive with huge files, and use little memory.

[Website](https://cleanerapps.dev/edit/) · [Download](https://github.com/crusell/cleaneredit/releases/latest/download/CleanerEdit.dmg) · ☕ [Buy me a coffee](https://buymeacoffee.com/crusell)

## What it does

- **Opens any file quickly, including multi-GB files.** Files are memory-mapped into a piece tree. The line index
  is built in the background. Rendering is Metal with a glyph atlas, and only visible lines are shaped. Files of
  any size can be edited and saved.
- **Hot exit.** Quitting never asks. Unsaved text, tabs, selections, scroll positions, windows and folders come
  back after a relaunch or a crash.
- **Power editing:**
  - multiple cursors;
  - find and replace with PCRE2 regex (JIT), run in parallel;
  - command palette, go to line, quick-open (⌘P);
  - optional minimap.
- **Folders:** sidebar, find and replace in files, live updates through FSEvents.
- **Syntax highlighting** with tree-sitter for 22 languages.
- **Markdown:** editing aids and a live preview. The preview never loads remote content.
- **Quick Look:** press Space on a Markdown file in Finder to see it rendered.
- **Multiple windows.** Tabs can be dragged between windows.
- **Open from Finder:** drag files onto a window to open them as tabs there, or use Services › Open in CleanerEdit
  on any selected files or folders. Give it a shortcut in System Settings › Keyboard › Keyboard Shortcuts › Services.
- **Line numbers** (optional), and a Markdown preview that keeps single line breaks.
- **Word wrap:** View › Word Wrap per document, on by default for Markdown.
- **Fonts:** pick any monospaced font and size in Settings › Editor. SF Mono is the default.
- **Accessibility:** VoiceOver text area over a sliding window around the caret, and accessible tabs.
- **Sandboxed** (App Sandbox, hardened runtime). Updates come through Sparkle 2 (EdDSA-signed appcast, opt-in
  automatic checks).

Not included: plugins, git integration, LSP, or anything else that would cost startup time or memory.

## Download

[Download the latest CleanerEdit](https://github.com/crusell/cleaneredit/releases/latest/download/CleanerEdit.dmg)
(signed and notarized, macOS 26 or later). The app updates itself through Sparkle.

## Development

The design and performance budgets are in [PLAN.md](PLAN.md). Notes on each part of the build are in
[docs/phases/](docs/phases/), the latest performance gate results in [docs/perf-results.md](docs/perf-results.md),
and release steps in [docs/RELEASE.md](docs/RELEASE.md).

### Building

Requirements:

- macOS 26 and Xcode 26.6 or later (CI builds with the newest Xcode on GitHub's macOS 26 runners).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Xcode project is generated from `project.yml` and is not
  committed.

| Command | What it does |
|---|---|
| `scripts/build.sh [Debug\|Release]` | Generates the project and builds an ad-hoc signed, sandboxed app into `build/DerivedData/Build/Products/<config>/CleanerEdit.app` |
| `scripts/test.sh [--perf]` | Runs the Swift package tests (`swift test`) and the app's hosted tests (`xcodebuild test`). `--perf` also runs the EditorCore benchmarks. CI runs it on every push and pull request |
| `scripts/gen-fixtures.sh` | Writes the large test fixtures (about 6 GB) to `Fixtures/`, which is gitignored |
| `scripts/perf-gate.sh` | The release performance gate: measures the whole PLAN 7 budget table and writes `docs/perf-results.md` |
| `scripts/soak.sh [seconds]` | Soak test: scripted editing for 8 hours by default, and checks that the footprint stays flat |
| `scripts/hotexit-harness.sh [runs]` | `kill -9` crash test for hot exit |
| `scripts/release/dry-run.sh` | Release pipeline without credentials: DMG, a throwaway-key appcast, signature check |

### Dependencies

Dependencies come only through SwiftPM from upstream:

- tree-sitter;
- swift-cmark (cmark-gfm);
- Sparkle.

PCRE2 and the tree-sitter grammars are vendored under `Vendor/`, with their licenses.

### Layout

- `App/`: the AppKit app.
  - `Sources/`: windows, editor view, Metal renderer, text input, sidebar, preview, settings, benchmarks.
  - `Tests/`, `PerfTests/`: the app's tests.
  - `Resources/`: privacy manifest and acknowledgements.
  - `QuickLook/`: the Quick Look extension for Markdown files.
- `Packages/EditorCore/`: the core, a Swift package that avoids Foundation on hot paths.
  - piece tree and line index;
  - search (memchr, PCRE2);
  - encodings;
  - folder index and find in files;
  - syntax highlighting;
  - `SessionCore`: hot-exit storage;
  - `MarkdownCore`: rendering for the preview.
- `Vendor/`: PCRE2 and the tree-sitter grammars, pinned.
- `scripts/`: build, test, fixture, measurement and release scripts.
- `docs/`: phase notes, performance results, release steps.

## License

MIT ([LICENSE](LICENSE)). Third-party licenses are listed in the app under Settings › Acknowledgements and in
`App/Resources/Acknowledgements.txt`.
