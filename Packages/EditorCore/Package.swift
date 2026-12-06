// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EditorCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
    ],
    dependencies: [
        .package(path: "../../Vendor/pcre2"),
        // tree-sitter runtime (PLAN 3.7). 0.26.x is the last release line with a SwiftPM manifest.
        .package(url: "https://github.com/tree-sitter/tree-sitter", exact: "0.26.13"),
        .package(path: "../../Vendor/tree-sitter-grammars"),
    ],
    targets: [
        .target(
            name: "EditorCore",
            dependencies: [
                .product(name: "CPCRE2", package: "pcre2"), "CMapGuard",
                .product(name: "TreeSitter", package: "tree-sitter"),
                .product(name: "CTreeSitterGrammars", package: "tree-sitter-grammars"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // SIGBUS guard for mapped files truncated by another process (PLAN 3.2). C: the handler must be
        // async-signal-safe.
        .target(name: "CMapGuard"),
        // Hot-exit session store (PLAN 5). Separate target: it uses Foundation (property lists, bookmarks' Data),
        // which EditorCore avoids (PLAN 3.12).
        .target(name: "SessionCore", dependencies: ["EditorCore"], swiftSettings: [.swiftLanguageMode(.v6)]),
        // Highlight/: one sample per language and its golden highlight file (HighlighterTests).
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"], resources: [.copy("Highlight")]),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "EditorCore"]),
        // Benchmarks. Skipped unless EDITORCORE_PERF=1 (scripts/test.sh --perf runs them in release).
        .testTarget(name: "EditorCorePerfTests", dependencies: [
            "EditorCore", .product(name: "TreeSitter", package: "tree-sitter"),
        ]),
    ]
)
