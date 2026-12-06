import Darwin
import TreeSitter
import XCTest
@testable import EditorCore

/// Highlighting costs on the 10 MB source fixtures (scripts/gen-fixtures.sh), printed as one line per file: full
/// parse from the piece tree (TSInput) and from one contiguous string, the tree's malloc bytes and node count, an
/// incremental reparse after a one-byte edit, and highlight queries over 2 KB (a screen) and 32 KB.
/// Skipped unless EDITORCORE_PERF=1 and the fixtures exist.
final class HighlightPerfTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../Fixtures").standardized

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["EDITORCORE_PERF"] == "1", "set EDITORCORE_PERF=1")
    }

    func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }
    func used() -> Int { Int(mstats().bytes_used) }

    func testReport() throws {
        for (name, lang) in [("source-10m.swift", SyntaxLanguage.swift), ("source-10m.c", .c), ("source-10m.js", .javascript)] {
            let path = Self.fixtures.appendingPathComponent(name).path
            try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "run scripts/gen-fixtures.sh")
            let text = PieceTree(indexing: try ByteSource(path: path))
            let g = try XCTUnwrap(Grammar.load(lang))

            // Piece tree (the app's path).
            let u0 = used()
            var t0 = now()
            var tree = try XCTUnwrap(Highlighter.parse(lang, text, old: nil))
            let parseMs = now() - t0
            let treeMB = Double(used() - u0) / 1048576
            let root = ts_tree_root_node(tree.pointer)
            let nodes = ts_node_descendant_count(root)
            XCTAssertFalse(ts_node_has_error(root), name)

            // Incremental reparse after one inserted byte in the middle.
            let mid = text.lineStart(containing: text.byteCount / 2)!
            let edited = text.inserting(Array("x".utf8), at: mid)
            let edit = try XCTUnwrap(Highlighter.edit(from: text, to: edited))
            t0 = now()
            tree = try XCTUnwrap(Highlighter.parse(lang, edited, old: tree.edited(edit)))
            let reparseMs = now() - t0
            _ = tree

            // Contiguous string, for comparison.
            let bytes = text.copyBytes(0..<text.byteCount)
            let parser = ts_parser_new()!
            ts_parser_set_language(parser, g.language)
            t0 = now()
            let st = bytes.withUnsafeBufferPointer { b in
                b.withMemoryRebound(to: CChar.self) { ts_parser_parse_string(parser, nil, $0.baseAddress, UInt32($0.count)) }
            }
            let stringMs = now() - t0
            ts_tree_delete(st); ts_parser_delete(parser)

            // Queries (the highlighter's own tree, parsed synchronously).
            let h = Highlighter(language: lang, deliveryQueue: DispatchQueue(label: "perf"))
            h.update(text)
            h.parseNow()
            var q: [String] = []
            for size in [2 << 10, 32 << 10] {
                var ts: [Double] = []
                for i in 0..<50 {
                    let start = text.lineStart(containing: text.byteCount / 2 + i * 1000)!
                    t0 = now()
                    _ = h.kinds(in: start..<(start + size))
                    ts.append(now() - t0)
                }
                ts.sort()
                q.append(String(format: "%dK p50 %.2f max %.2f ms", size >> 10, ts[25], ts[49]))
            }
            print(String(format: "%@: parse %.0f ms (string %.0f ms), tree %.0f MB malloc, %d nodes, reparse %.1f ms, query %@",
                         name, parseMs, stringMs, treeMB, nodes, reparseMs, q.joined(separator: ", ")))
        }
    }
}
