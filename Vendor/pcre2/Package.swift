// swift-tools-version: 6.0
// Vendored PCRE2 10.49 (https://github.com/PCRE2Project/pcre2, tag pcre2-10.49,
// commit 6f9d7c1373262c541324a16a358785b33ef116cf) with sljit at
// de0259c7aaf36aa40cba8014f3fad3edde9307f9. PCRE2 has no SwiftPM manifest upstream.
// Licenses: LICENCE.md (PCRE2, BSD-3-Clause), deps/sljit/LICENSE (BSD-2-Clause).
import PackageDescription

let package = Package(
    name: "CPCRE2",
    platforms: [.macOS("26.0")],
    products: [.library(name: "CPCRE2", targets: ["CPCRE2"])],
    targets: [
        .target(
            name: "CPCRE2",
            path: ".",
            exclude: ["LICENCE.md", "COPYING", "deps", "README.md"],
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .define("PCRE2_CODE_UNIT_WIDTH", to: "8"),
            ]
        )
    ]
)
