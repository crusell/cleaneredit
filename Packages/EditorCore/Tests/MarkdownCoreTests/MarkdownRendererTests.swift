import Foundation
import Testing
@testable import MarkdownCore

/// cmark-gfm's spec files (CommonMark spec.txt, GFM extensions.txt, regression.txt) run through our pipeline:
/// `MarkdownRenderer.blocks` (block by block, footnotes grouped) concatenated. The files come from the SwiftPM
/// checkout of swift-cmark; the expected HTML is compared exactly, as cmark-gfm's own runner does (--no-normalize).
struct SpecExample {
    let number: Int
    let markdown: String
    let html: String
    let extensions: [String]
    let line: Int
}

func specExamples(_ file: String) throws -> [SpecExample] {
    let here = URL(fileURLWithPath: #filePath)
    let checkout = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/checkouts/swift-cmark/test/\(file)")
    let text = try String(contentsOf: checkout, encoding: .utf8)
    let fence = String(repeating: "`", count: 32)
    var out: [SpecExample] = []
    var state = 0, md = "", html = "", exts: [String] = [], number = 0, start = 0
    for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        let line = String(raw) + "\n"
        let l = raw.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix(fence + " example") {
            state = 1
            exts = l.dropFirst(32 + " example".count).split(separator: " ").map(String.init)
            start = i + 1
        } else if l == fence {
            state = 0
            number += 1
            if !exts.contains("disabled") {
                out.append(SpecExample(number: number, markdown: md.replacingOccurrences(of: "→", with: "\t"),
                                       html: html.replacingOccurrences(of: "→", with: "\t"), extensions: exts, line: start))
            }
            md = ""; html = ""
        } else if l == "." && state == 1 {
            state = 2
        } else if state == 1 {
            md += line
        } else if state == 2 {
            html += line
        }
    }
    return out
}

@Suite struct MarkdownSpecTests {
    func run(_ file: String, extensions: [String], footnotes: Bool) throws -> (Int, [String]) {
        let examples = try specExamples(file)
        var failures: [String] = []
        for e in examples {
            let exts = Array(Set(extensions + e.extensions.filter { $0 != "footnotes" }))
            let got = MarkdownRenderer.html(e.markdown, extensions: exts, footnotes: footnotes || e.extensions.contains("footnotes"),
                                            hardBreaks: false)
            // cmark-gfm's runner: "<IGNORE>" examples only have to not crash.
            if got != e.html && e.html.trimmingCharacters(in: .whitespacesAndNewlines) != "<IGNORE>" { failures.append("#\(e.number) (line \(e.line)): expected \(e.html.debugDescription), got \(got.debugDescription)") }
        }
        return (examples.count, failures)
    }

    @Test func commonMarkSpec() throws {
        let (n, failures) = try run("spec.txt", extensions: [], footnotes: false)
        #expect(n > 600)
        #expect(failures.isEmpty, "\(failures.count) of \(n) failed:\n\(failures.prefix(10).joined(separator: "\n"))")
    }

    @Test func gfmExtensionsSpec() throws {
        let (n, failures) = try run("extensions.txt",
                                    extensions: ["table", "strikethrough", "autolink", "tagfilter", "tasklist"], footnotes: true)
        #expect(n > 25)
        #expect(failures.isEmpty, "\(failures.count) of \(n) failed:\n\(failures.prefix(10).joined(separator: "\n"))")
    }

    @Test func regressions() throws {
        let (n, failures) = try run("regression.txt", extensions: [], footnotes: false)
        #expect(n > 10)
        #expect(failures.isEmpty, "\(failures.count) of \(n) failed:\n\(failures.prefix(10).joined(separator: "\n"))")
    }
}

@Suite struct MarkdownBlockTests {
    @Test func singleLineBreaksShowAsBreaks() {
        #expect(MarkdownRenderer.html("one\ntwo\n") == "<p>one<br />\ntwo</p>\n")
        #expect(MarkdownRenderer.html("one\ntwo\n", hardBreaks: false) == "<p>one\ntwo</p>\n")
    }

    @Test func blocksCarrySourceLines() {
        let md = "# Title\n\nPara one\nstill one\n\n- a\n- b\n\n```\ncode\n```\n"
        let b = MarkdownRenderer.blocks(Array(md.utf8))
        // cmark ends a list after the blank line that follows it.
        #expect(b.map(\.lines) == [1...1, 3...4, 6...8, 9...11])
        #expect(b[0].html == "<h1>Title</h1>\n")
    }

    @Test func footnotesGroupedAtEnd() {
        let md = "Text[^1] and[^2].\n\n[^1]: One.\n[^2]: Two.\n\nAfter.\n"
        let b = MarkdownRenderer.blocks(Array(md.utf8))
        #expect(b.count == 3)
        #expect(b.last?.lines == nil)
        #expect(b.last?.html.hasPrefix("<section class=\"footnotes\"") == true)
        #expect(b.last?.html.components(separatedBy: "<li ").count == 3)
    }

    @Test func tagFilterAndTaskLists() {
        let html = MarkdownRenderer.html("- [x] done\n- [ ] todo\n\n<script>alert(1)</script>\n")
        #expect(html.contains("<input type=\"checkbox\" checked=\"\" disabled=\"\" />"))
        #expect(html.contains("&lt;script>"))
        #expect(!html.contains("<script>"))
    }

    @Test func invalidUTF8IsReplaced() {
        let b = MarkdownRenderer.blocks([0x61, 0xFF, 0x62])
        #expect(b.first?.html == "<p>a\u{FFFD}b</p>\n")
    }

    @Test func diffOfOneChangedBlock() {
        let old = MarkdownRenderer.blocks(Array("# A\n\nx\n\ny\n\nz\n".utf8))
        let new = MarkdownRenderer.blocks(Array("# A\n\nx changed\n\ny\n\nz\n".utf8))
        let d = MarkdownBlockDiff(old: old, new: new)
        #expect(d.start == 1 && d.removed == 1 && d.inserted.count == 1 && d.lineDelta == 0)
        #expect(d.apply(to: old) == new)
    }

    @Test func diffShiftsLinesBelow() {
        let old = MarkdownRenderer.blocks(Array("# A\n\nx\n\ny\n\nz\n".utf8))
        let new = MarkdownRenderer.blocks(Array("# A\n\nx\nmore\n\ny\n\nz\n".utf8))
        let d = MarkdownBlockDiff(old: old, new: new)
        #expect(d.start == 1 && d.removed == 1 && d.inserted.count == 1 && d.lineDelta == 1)
        #expect(d.apply(to: old) == new)
        let noChange = MarkdownBlockDiff(old: new, new: new)
        #expect(noChange.isEmpty)
    }

    @Test func diffRandomEditsReproduceNewBlocks() {
        var rng = SystemRandomNumberGenerator()
        let pieces = ["# H\n", "para\n", "\n", "- item\n", "1. one\n", "> quote\n", "```\n", "| a | b |\n|---|---|\n| 1 | 2 |\n", "x[^n]\n", "[^n]: note\n"]
        var text = (0..<40).map { _ in pieces.randomElement(using: &rng)! }
        var old = MarkdownRenderer.blocks(Array(text.joined().utf8))
        for _ in 0..<300 {
            let i = Int.random(in: 0...text.count, using: &rng)
            if Bool.random(using: &rng) || text.isEmpty { text.insert(pieces.randomElement(using: &rng)!, at: i) } else { text.remove(at: min(i, text.count - 1)) }
            let new = MarkdownRenderer.blocks(Array(text.joined().utf8))
            #expect(MarkdownBlockDiff(old: old, new: new).apply(to: old) == new)
            old = new
        }
    }
}
