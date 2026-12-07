@testable import EditorCore
import Foundation
import TreeSitter
import XCTest

final class HighlighterTests: XCTestCase {
    func testEveryQueryCompiles() {
        XCTAssertEqual(Grammar.check(), [:])
    }

    // MARK: Golden files

    /// Sample file of each language → its detected language.
    static let samples: [(String, SyntaxLanguage)] = [
        ("sample.md", .markdown), ("sample.json", .json), ("sample.yaml", .yaml), ("sample.toml", .toml),
        ("sample.html", .html), ("sample.xml", .xml), ("sample.css", .css), ("sample.js", .javascript),
        ("sample.ts", .typescript), ("sample.tsx", .tsx), ("sample.py", .python), ("sample.rs", .rust),
        ("sample.swift", .swift), ("sample.go", .go), ("sample.c", .c), ("sample.cpp", .cpp), ("sample.cs", .csharp),
        ("sample.java", .java), ("sample.kt", .kotlin), ("sample.php", .php), ("sample.rb", .ruby),
        ("sample.sh", .shell), ("sample.sql", .sql),
    ]

    /// Highlights each sample and compares with `<sample>.golden`. `UPDATE_GOLDENS=1 swift test` rewrites them.
    func testGoldenFiles() throws {
        XCTAssertEqual(Set(Self.samples.map(\.1)), Set(SyntaxLanguage.allCases))
        let dir = try XCTUnwrap(Bundle.module.url(forResource: "Highlight", withExtension: nil))
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Highlight")
        let update = ProcessInfo.processInfo.environment["UPDATE_GOLDENS"] == "1"
        for (name, expected) in Self.samples {
            let bytes = Array(try Data(contentsOf: dir.appendingPathComponent(name)))
            let lang = SyntaxLanguage.detect(fileName: name, firstLine: bytes.prefix { $0 != 10 })
            XCTAssertEqual(lang, expected, name)
            let h = Highlighter(language: expected)
            h.update(PieceTree(bytes))
            h.parseNow()
            XCTAssertFalse(h.treeHasError, "\(name) has syntax errors")
            let all = h.kinds(in: 0..<bytes.count)
            let golden = Self.render(bytes, all)
            let kinds = Set(all)
            XCTAssertGreaterThanOrEqual(kinds.count, 4, "\(name): too few highlight kinds \(kinds)")
            let goldenURL = sourceDir.appendingPathComponent(name + ".golden")
            if update {
                try golden.write(to: goldenURL, atomically: true, encoding: .utf8)
            } else {
                let want = try String(contentsOf: dir.appendingPathComponent(name + ".golden"), encoding: .utf8)
                XCTAssertEqual(golden, want, "\(name) differs from its golden file")
            }
        }
    }

    /// One line per run of a highlight kind: `line:column kind "text"` (runs split at line ends).
    static func render(_ bytes: [UInt8], _ kinds: [HighlightKind]) -> String {
        var out = ""
        var line = 1, lineStart = 0, i = 0
        while i < bytes.count {
            if bytes[i] == 10 { line += 1; lineStart = i + 1; i += 1; continue }
            let k = kinds[i]
            var j = i + 1
            while j < bytes.count, kinds[j] == k, bytes[j] != 10 { j += 1 }
            if k != .plain {
                let text = String(decoding: bytes[i..<j], as: UTF8.self).replacingOccurrences(of: "\t", with: "\\t")
                out += "\(line):\(i - lineStart + 1) \(k) \"\(text)\"\n"
            }
            i = j
        }
        return out
    }

    // MARK: Incremental parsing

    /// Random edits: after each, the edited-and-reparsed tree highlights exactly like a fresh parse of the new text.
    func testIncrementalEditsMatchFreshParse() throws {
        let dir = try XCTUnwrap(Bundle.module.url(forResource: "Highlight", withExtension: nil))
        var rng = SystemRandomNumberGenerator()
        for (name, lang) in [("sample.swift", SyntaxLanguage.swift), ("sample.js", .javascript), ("sample.md", .markdown),
                             ("sample.py", .python)] {
            var text = PieceTree(Array(try Data(contentsOf: dir.appendingPathComponent(name))))
            let h = Highlighter(language: lang)
            h.update(text)
            h.parseNow()
            let snippets: [[UInt8]] = [Array("x".utf8), Array("\"".utf8), Array("// c\n".utf8), Array("\n".utf8), []]
            for _ in 0..<40 {
                let a = Int.random(in: 0...text.byteCount, using: &rng)
                let b = min(text.byteCount, a + Int.random(in: 0...3, using: &rng))
                text = text.replacing(a..<b, with: snippets.randomElement(using: &rng)!)
                h.update(text)
                h.parseNow()
                let fresh = Highlighter(language: lang)
                fresh.update(text)
                fresh.parseNow()
                XCTAssertEqual(h.kinds(in: 0..<text.byteCount), fresh.kinds(in: 0..<text.byteCount), name)
            }
        }
    }

    /// Before the reparse lands, the edited old tree already follows the new text: highlights after the edit move.
    func testEditedTreeShiftsBeforeReparse() {
        let h = Highlighter(language: .swift)
        let t1 = PieceTree(Array("let a = 1\nfunc f() {}\n".utf8))
        h.update(t1)
        h.parseNow()
        let t2 = t1.inserting(Array("    ".utf8), at: 0)
        h.update(t2)       // no parseNow: background parse not delivered yet (main queue not run)
        let k = h.kinds(in: 0..<t2.byteCount)
        let funcAt = Array("    let a = 1\n".utf8).count
        XCTAssertEqual(k[funcAt], .keyword)
        XCTAssertEqual(k[4], .keyword)            // "let" moved by four bytes
    }

    func testBackgroundParseDelivers() {
        let queue = DispatchQueue(label: "test.delivery")
        let h = Highlighter(language: .json, deliveryQueue: queue)
        let done = expectation(description: "parsed")
        queue.sync {
            h.onUpdate = { done.fulfill() }
            h.update(PieceTree(Array("{\"a\": 1}".utf8)))
        }
        wait(for: [done], timeout: 10)
        queue.sync {
            XCTAssertTrue(h.hasTree)
            XCTAssertEqual(h.kinds(in: 1..<4), [.property, .property, .property])
        }
    }

    func testChangedRange() {
        let a = PieceTree(Array("hello world".utf8))
        var r = Highlighter.changedRange(a, a.replacing(6..<11, with: Array("there".utf8)))
        XCTAssertEqual(r.start, 6); XCTAssertEqual(r.oldEnd, 11); XCTAssertEqual(r.newEnd, 11)
        r = Highlighter.changedRange(a, a.inserting(Array("big ".utf8), at: 6))
        XCTAssertEqual(r.start, 6); XCTAssertEqual(r.oldEnd, 6); XCTAssertEqual(r.newEnd, 10)
        r = Highlighter.changedRange(a, a.deleting(0..<6))
        XCTAssertEqual(r.start, 0); XCTAssertEqual(r.oldEnd, 6); XCTAssertEqual(r.newEnd, 0)
        // Ambiguous insertions ("l" into "ll") stay consistent: equal prefix + suffix cover the rest.
        r = Highlighter.changedRange(a, a.inserting(Array("l".utf8), at: 3))
        XCTAssertEqual(r.oldEnd - r.start, 0); XCTAssertEqual(r.newEnd - r.start, 1)
        r = Highlighter.changedRange(a, a)
        XCTAssertEqual(r.oldEnd, r.start); XCTAssertEqual(r.newEnd, r.start)
        // Equal text in separate storage (no shared pieces): also no change.
        r = Highlighter.changedRange(a, PieceTree(Array("hello world".utf8)))
        XCTAssertEqual(r.oldEnd, r.start); XCTAssertEqual(r.newEnd, r.start)
    }

    func testSizeLimit() {
        let h = Highlighter(language: .json)
        h.update(PieceTree([UInt8](repeating: 32, count: Highlighter.sizeLimit + 1)))
        h.parseNow()
        XCTAssertFalse(h.hasTree)
        XCTAssertEqual(h.kinds(in: 0..<10), [])
    }

    func testPurgeAndReparse() {
        let h = Highlighter(language: .json)
        let t = PieceTree(Array("[true]".utf8))
        h.update(t)
        h.parseNow()
        h.purge()
        XCTAssertFalse(h.hasTree)
        h.update(t)
        h.parseNow()
        XCTAssertEqual(h.kinds(in: 1..<5), [.builtin, .builtin, .builtin, .builtin])
    }

    /// A tree, its copies and its reparsed successors share one malloc zone of their own, which goes away with the
    /// last of them; a fresh parse starts another zone.
    func testTreesLiveInTheirOwnZone() throws {
        func zoneName(_ t: SyntaxTree) -> String? {
            malloc_zone_from_ptr(UnsafeRawPointer(t.pointer)).flatMap { malloc_get_zone_name($0) }.map { String(cString: $0) }
        }
        let t1 = PieceTree(Array("[1, 2]".utf8)), t2 = PieceTree(Array("[1, 2, 3]".utf8))
        var tree: SyntaxTree? = try XCTUnwrap(Highlighter.parse(.json, t1, old: nil))
        XCTAssertEqual(zoneName(tree!), "tree-sitter")
        let edit = try XCTUnwrap(Highlighter.edit(from: t1, to: t2))
        let next = try XCTUnwrap(Highlighter.parse(.json, t2, old: tree!.edited(edit)))
        XCTAssertTrue(next.zone === tree!.zone)
        weak let zone = tree!.zone
        tree = nil
        XCTAssertNotNil(zone, "still used by the reparsed tree")
        XCTAssertFalse(ts_node_has_error(ts_tree_root_node(next.pointer)))
        let fresh = try XCTUnwrap(Highlighter.parse(.json, t2, old: nil))
        XCTAssertFalse(fresh.zone === next.zone)
    }

    // MARK: Detection

    func testDetection() {
        func d(_ name: String?, _ first: String = "") -> SyntaxLanguage? {
            SyntaxLanguage.detect(fileName: name, firstLine: Array(first.utf8))
        }
        XCTAssertEqual(d("README.md"), .markdown)
        XCTAssertEqual(d("a.JSON"), .json)
        XCTAssertEqual(d("main.cc"), .cpp)
        XCTAssertEqual(d("x.h"), .c)
        XCTAssertEqual(d("Gemfile"), .ruby)
        XCTAssertEqual(d(".zshrc"), .shell)
        XCTAssertEqual(d("Info.plist"), .xml)
        XCTAssertEqual(d("App.tsx"), .tsx)
        XCTAssertNil(d("notes.txt"))
        XCTAssertNil(d("Makefile"))
        XCTAssertEqual(d("run", "#!/bin/bash"), .shell)
        XCTAssertEqual(d("tool", "#!/usr/bin/env python3"), .python)
        XCTAssertEqual(d(nil, "#!/usr/bin/env -S node --harmony"), .javascript)
        XCTAssertEqual(d("script", "#!/usr/local/bin/ruby2.7 -w"), .ruby)
        XCTAssertNil(d("script", "# not a shebang"))
        XCTAssertEqual(HighlightKind.forCapture("keyword.control.flow"), .keyword)
        XCTAssertEqual(HighlightKind.forCapture("markup.heading.1"), .heading)
        XCTAssertNil(HighlightKind.forCapture("_name"))
        XCTAssertNil(HighlightKind.forCapture("spell"))
    }
}
