import Darwin
import XCTest
@testable import EditorCore

/// Core benchmarks (PLAN 7 "How to measure"). Skipped unless EDITORCORE_PERF=1; run in release via
/// `scripts/test.sh --perf`. Sizes are in-memory so no fixture files are needed.
final class CorePerfTests: XCTestCase {
    static let size = 256 << 20
    nonisolated(unsafe) static var source: ByteSource = {
        // 256 MB of ~80-byte lines.
        let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        memset(p, 0x61, size)
        for i in stride(from: 79, to: size, by: 80) { p.storeBytes(of: 10, toByteOffset: i, as: UInt8.self) }
        defer { p.deallocate() }
        return ByteSource(bytes: UnsafeRawBufferPointer(start: p, count: size))
    }()

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EDITORCORE_PERF"] == "1", "set EDITORCORE_PERF=1")
    }

    func testCountNewlinesThroughput() {
        let s = Self.source
        var n = 0
        measure(metrics: [XCTClockMetric()]) { n = countNewlines(s.bytes) }
        XCTAssertEqual(n, Self.size / 80)
    }

    func testMemchrCountBaseline() {
        let s = Self.source
        var n = 0
        measure(metrics: [XCTClockMetric()]) {
            n = 0
            var p = s.base!
            let end = s.base! + s.count
            while let hit = memchr(p, 10, end - p) { n += 1; p = UnsafeRawPointer(hit) + 1 }
        }
        XCTAssertEqual(n, Self.size / 80)
    }

    func testParallelLineIndex() {
        let s = Self.source
        measure(metrics: [XCTClockMetric()]) {
            let exp = expectation(description: "index")
            Task { _ = await LineIndex.build(s); exp.fulfill() }
            wait(for: [exp], timeout: 30)
        }
    }

    func testRandomEditsAndLookups() {
        let counts = LineIndex.chunkCounts(Self.source, range: 0..<LineIndex.chunkCount(Self.source))
        let base = PieceTree(original: Self.source, chunkNewlines: counts)
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            var rng = SystemRandomNumberGenerator()
            var t = base
            for _ in 0..<10_000 {
                let at = Int.random(in: 0..<t.byteCount, using: &rng)
                t = Bool.random(using: &rng) ? t.inserting([0x42, 10], at: at) : t.deleting(at..<min(t.byteCount, at + 3))
                _ = t.lineStart(Int.random(in: 0...t.newlineCount, using: &rng))
            }
        }
    }

    func testRegexJITScan() throws {
        let re = try PCRE2Regex("a{5}\\nb")
        XCTAssertTrue(re.isJIT)
        let s = Self.source
        measure(metrics: [XCTClockMetric()]) { _ = try? re.firstMatch(in: s.bytes) }
    }

    /// Literal search over 256 MB (Phase 1: single-threaded memmem over 1 MB windows; Phase 4 parallelizes).
    func testLiteralSearchCount() {
        let counts = LineIndex.chunkCounts(Self.source, range: 0..<LineIndex.chunkCount(Self.source))
        let t = PieceTree(original: Self.source, chunkNewlines: counts).inserting(Array("needle".utf8), at: Self.size - 100)
        var n: Int?
        measure(metrics: [XCTClockMetric()]) { n = LiteralSearch("needle").count(in: t) }
        XCTAssertEqual(n, 1)
    }

    func testLiteralSearchCaseInsensitiveCount() {
        let counts = LineIndex.chunkCounts(Self.source, range: 0..<LineIndex.chunkCount(Self.source))
        let t = PieceTree(original: Self.source, chunkNewlines: counts).inserting(Array("NeEdLe".utf8), at: Self.size - 100)
        var n: Int?
        measure(metrics: [XCTClockMetric()]) { n = LiteralSearch("needle", caseSensitive: false).count(in: t) }
        XCTAssertEqual(n, 1)
    }

    /// Encoded save of 256 MB as UTF-8 (copy) and UTF-16 (transcode), into memory.
    func testEncodeThroughput() throws {
        let counts = LineIndex.chunkCounts(Self.source, range: 0..<LineIndex.chunkCount(Self.source))
        let t = PieceTree(original: Self.source, chunkNewlines: counts)
        measure(metrics: [XCTClockMetric()]) {
            var total = 0
            try? DocumentIO.encode(t, as: EncodingInfo(.utf16LE)) { b, _ in total += b.count }
            XCTAssertEqual(total, Self.size * 2)
        }
    }

    // MARK: Phase 4

    func indexedTree() -> PieceTree {
        PieceTree(original: Self.source, chunkNewlines: LineIndex.chunkCounts(Self.source, range: 0..<LineIndex.chunkCount(Self.source)))
    }

    func wait<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) -> T? {
        let exp = expectation(description: "async")
        nonisolated(unsafe) var out: T?
        Task { out = try? await body(); exp.fulfill() }
        wait(for: [exp], timeout: 120)
        return out
    }

    /// 1,000 cursors spread over 256 MB, typing: one edit per keystroke (PLAN 8 Phase 4: keystroke budget).
    func testThousandCursorsTyping() {
        let t = indexedTree()
        let lines = t.newlineCount
        let carets = (0..<1000).map { t.lineStart($0 * (lines / 1000)) }
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let b = EditBuffer(tree: t)
            b.setSelections(carets.map { Selection(caret: $0) }, primary: 0)
            for i in 0..<100 { b.insert(String(UnicodeScalar(UInt8(97 + i % 26)))) }
            XCTAssertEqual(b.tree.byteCount, Self.size + 100_000)
        }
    }

    /// Parallel regex count over 256 MB (PLAN 7: regex, 1 GB, all matches < 2 s).
    func testRegexParallelCount() throws {
        let t = indexedTree().inserting(Array("ERROR 42\n".utf8), at: Self.size / 2)
        let s = try XCTUnwrap(try TextSearch(SearchQuery(#"ERROR \d+"#, isRegex: true)))
        var n: Int?
        measure(metrics: [XCTClockMetric()]) { n = wait { try await s.count(in: t) } ?? nil }
        XCTAssertEqual(n, 1)
    }

    /// Literal count, parallel chunks (Phase 3: single-threaded 137 ms for 256 MB).
    func testLiteralParallelCount() throws {
        let t = indexedTree().inserting(Array("needle".utf8), at: Self.size - 100)
        let s = try XCTUnwrap(try TextSearch(SearchQuery("needle")))
        var n: Int?
        measure(metrics: [XCTClockMetric()]) { n = wait { try await s.count(in: t) } ?? nil }
        XCTAssertEqual(n, 1)
    }

    /// Replace all with 3.3M matches (one per line), streamed to a file.
    func testReplaceAllStreamed() throws {
        let t = indexedTree()
        let s = try XCTUnwrap(try TextSearch(SearchQuery("a\n", isRegex: false)))
        let dir = NSTemporaryDirectory()
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric()]) {
            let r = wait { try await s.replaceAll(in: t, with: ReplacementTemplate(literal: "b\n"), outputDirectory: dir) }
            if case .rewritten(let nt, let n, let path)?? = r {
                XCTAssertEqual(n, Self.size / 80)
                XCTAssertEqual(nt.byteCount, Self.size)
                if let path { unlink(path) }
            } else {
                XCTFail("expected rewrite")
            }
        }
    }
}

/// Folder benchmarks (PLAN 7 folder budgets) over the generated fixtures (scripts/gen-fixtures.sh); skipped when
/// they are missing. The app-level numbers (sandboxed, tree shown, footprint) come from `scripts/measure-folder.sh`.
final class FolderPerfTests: XCTestCase {
    static var fixtures: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../Fixtures").standardized.path
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EDITORCORE_PERF"] == "1", "set EDITORCORE_PERF=1")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.fixtures + "/folder-100k/.fixture-complete"), "no folder fixture")
    }

    func testIndex100k() {
        let index = FolderIndex(scanner: FolderScanner(root: Self.fixtures + "/folder-100k"))
        measure(metrics: [XCTClockMetric()]) { index.build() }
        XCTAssertEqual(index.snapshot.count, 100_002)              // + .gitignore, .fixture-complete
        print("folder-100k index: \(index.snapshot.count) paths, \(index.snapshot.memoryBytes / 1024) KB")
    }

    func testQuickOpenRank100k() {
        let index = FolderIndex(scanner: FolderScanner(root: Self.fixtures + "/folder-100k"))
        index.build()
        let list = index.snapshot
        var hits: [FuzzyPath.Hit] = []
        measure(metrics: [XCTClockMetric()]) {
            for q in ["f", "file", "p3m4", "file09999render.swift", "zzzz"] { hits = FuzzyPath.search(q, in: list) }
        }
        XCTAssertTrue(hits.isEmpty)
    }

    func testFindInFiles1GB() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.fixtures + "/folder-50k-1g/.fixture-complete"), "no 1 GB folder")
        let root = Self.fixtures + "/folder-50k-1g"
        let index = FolderIndex(scanner: FolderScanner(root: root))
        index.build()
        let list = index.snapshot
        let search = try XCTUnwrap(try TextSearch("needle"))
        measure(metrics: [XCTClockMetric()]) {
            let exp = expectation(description: "find")
            Task {
                let s = try! await FindInFiles.run(search, root: root, files: list) { _ in }
                print("find in files: \(s.filesSearched) files, \(s.matches) matches, limit \(s.limitReached)")
                exp.fulfill()
            }
            wait(for: [exp], timeout: 60)
        }
    }
}
