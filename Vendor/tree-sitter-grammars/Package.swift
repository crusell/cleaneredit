// swift-tools-version: 6.0
// tree-sitter grammars for syntax highlighting (PLAN 3.7), vendored from their upstream repositories by
// scripts/vendor-grammars.sh at the pinned versions listed in README.md. Each grammar's license is in licenses/.
// The upstream SwiftPM manifests are not used; README.md explains why.
import PackageDescription

let package = Package(
    name: "CTreeSitterGrammars",
    platforms: [.macOS("26.0")],
    products: [.library(name: "CTreeSitterGrammars", targets: ["CTreeSitterGrammars"])],
    targets: [
        .target(
            name: "CTreeSitterGrammars",
            path: ".",
            exclude: ["README.md", "licenses", "queries", "tables", "src/yaml/schema.core.c"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                // Generated parsers and upstream scanners: their warnings are not ours to fix.
                .unsafeFlags(["-w"]),
            ],
            linkerSettings: [.linkedLibrary("compression")]
        )
    ]
)
