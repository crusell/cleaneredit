// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EditorCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
        .library(name: "SessionCore", targets: ["SessionCore"]),
    ],
    dependencies: [.package(path: "../../Vendor/pcre2")],
    targets: [
        .target(
            name: "EditorCore",
            dependencies: [.product(name: "CPCRE2", package: "pcre2"), "CMapGuard"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // SIGBUS guard for mapped files truncated by another process (PLAN 3.2). C: the handler must be
        // async-signal-safe.
        .target(name: "CMapGuard"),
        // Hot-exit session store (PLAN 5). Separate target: it uses Foundation (property lists, bookmarks' Data),
        // which EditorCore avoids (PLAN 3.12).
        .target(name: "SessionCore", dependencies: ["EditorCore"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore", "EditorCore"]),
        // Benchmarks. Skipped unless EDITORCORE_PERF=1 (scripts/test.sh --perf runs them in release).
        .testTarget(name: "EditorCorePerfTests", dependencies: ["EditorCore"]),
    ]
)
