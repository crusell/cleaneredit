// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EditorCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
        .library(name: "MarkdownCore", targets: ["MarkdownCore"]),
    ],
    dependencies: [
        .package(path: "../../Vendor/pcre2"),
        // tree-sitter runtime (PLAN 3.7). 0.26.x is the last release line with a SwiftPM manifest.
        .package(url: "https://github.com/tree-sitter/tree-sitter", exact: "0.26.13"),
        .package(path: "../../Vendor/tree-sitter-grammars"),
        // cmark-gfm for the Markdown preview (PLAN 6), Apple's SwiftPM-packaged fork of github/cmark-gfm.
        .package(url: "https://github.com/swiftlang/swift-cmark", exact: "0.9.0"),
    ],
    targets: [
        .target(
            name: "EditorCore",
            dependencies: [
                .product(name: "CPCRE2", package: "pcre2"), "CMapGuard", "CTreeSitterZone",
                .product(name: "TreeSitter", package: "tree-sitter"),
                .product(name: "CTreeSitterGrammars", package: "tree-sitter-grammars"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // SIGBUS guard for mapped files truncated by another process (PLAN 3.2). C: the handler must be
        // async-signal-safe.
        .target(name: "CMapGuard"),
        // tree-sitter's own malloc zone, so pages freed with dropped syntax trees go back to the system (PLAN 3.12).
        .target(name: "CTreeSitterZone", dependencies: [.product(name: "TreeSitter", package: "tree-sitter")]),
        // Hot-exit session store (PLAN 5). Separate target: it uses Foundation (property lists, bookmarks' Data),
        // which EditorCore avoids (PLAN 3.12).
        .target(name: "SessionCore", dependencies: ["EditorCore"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // Highlight/: one sample per language and its golden highlight file (HighlighterTests).
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"], resources: [.copy("Highlight")]),
        // Markdown to HTML blocks for the preview (PLAN 6). Separate from EditorCore: only the app's preview uses it.
        .target(name: "MarkdownCore", dependencies: [
            .product(name: "cmark-gfm", package: "swift-cmark"),
            .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
        ], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "MarkdownCoreTests", dependencies: ["MarkdownCore"]),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "EditorCore"]),
        // Benchmarks. Skipped unless EDITORCORE_PERF=1 (scripts/test.sh --perf runs them in release).
        .testTarget(name: "EditorCorePerfTests", dependencies: [
            "EditorCore", .product(name: "TreeSitter", package: "tree-sitter"),
        ]),
    ]
)
