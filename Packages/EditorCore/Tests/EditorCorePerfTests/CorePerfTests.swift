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
}
