// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EditorCore",
    platforms: [.macOS("26.0")],
    products: [.library(name: "EditorCore", targets: ["EditorCore"])],
    dependencies: [.package(path: "../../Vendor/pcre2")],
    targets: [
        .target(
            name: "EditorCore",
            dependencies: [.product(name: "CPCRE2", package: "pcre2")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
        // Benchmarks. Skipped unless EDITORCORE_PERF=1 (scripts/test.sh --perf runs them in release).
        .testTarget(name: "EditorCorePerfTests", dependencies: ["EditorCore"]),
    ]
)
