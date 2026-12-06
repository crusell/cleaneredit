import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

/// App performance tests (PLAN 7: XCTest metrics). Frame building for scroll steps through a 64 MB generated
/// document, measured with clock, CPU and memory metrics. The full-size fixture runs live in scripts/measure.sh.
@MainActor
final class RenderPerfTests: XCTestCase {
    static let doc: Document = {
        let line = Array("2026-12-06T10:00:00.000Z INFO worker-3 request id=0000000 path=/api/v1/items status=200 ms=12\n".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64 << 20)
        while bytes.count < 64 << 20 { bytes.append(contentsOf: line) }
        let d = Document()
        d.buffer.replace(0..<0, with: bytes)
        d.buffer.setCaret(0)
        return d
    }()

    func testScrollFrameBuild() throws {
        let view = try XCTUnwrap(EditorView(document: Self.doc))
        view.frame = NSRect(x: 0, y: 0, width: 1400, height: 900)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()], options: options) {
            for _ in 0..<120 {
                view.scroll(by: CGSize(width: 0, height: 60))
                view.renderFrame()
            }
        }
        // No timing assertion here: tests run the unoptimized Debug build. Budgets are checked on the
        // Release build by scripts/measure.sh (docs/phases/phase-0.md).
    }

    func testJumpToMiddleAndEnd() throws {
        let view = try XCTUnwrap(EditorView(document: Self.doc))
        view.frame = NSRect(x: 0, y: 0, width: 1400, height: 900)
        view.layoutSubtreeIfNeeded()
        measure(metrics: [XCTClockMetric()]) {
            view.scrollTo(offset: Self.doc.tree.byteCount / 2)
            view.renderFrame()
            view.scrollTo(offset: Self.doc.tree.byteCount)
            view.renderFrame()
        }
    }
}
