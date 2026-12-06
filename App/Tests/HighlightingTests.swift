import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

/// Phase 6: syntax highlighting in the editor view and minimap, detection, thresholds, dropping trees.
@MainActor
final class HighlightingTests: XCTestCase {
    func makeView(_ text: String, syntax: SyntaxLanguage?, size: NSSize = NSSize(width: 900, height: 400)) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(0)
        doc.syntaxOverride = .some(syntax)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        return view
    }

    /// Waits for the background parse to land.
    func waitForTree(_ v: EditorView) {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let h = v.document.highlighter, h.hasTree, !h.isParsing { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        v.renderFrame()
    }

    /// Colors of the glyph quads, in drawing order.
    func glyphColors(_ v: EditorView, _ theme: EditorView.Theme) -> [UInt32] {
        v.buildQuads(theme: theme).filter { $0.kind == 1 }.map(\.color)
    }

    func testGlyphsGetSyntaxColors() throws {
        let v = try makeView("let x = \"s\" // note\n", syntax: .swift)
        waitForTree(v)
        let theme = EditorView.Theme.current(dark: false)
        let colors = glyphColors(v, theme)
        let kw = theme.syntax[Int(HighlightKind.keyword.rawValue)]
        let str = theme.syntax[Int(HighlightKind.string.rawValue)]
        let comment = theme.syntax[Int(HighlightKind.comment.rawValue)]
        XCTAssertEqual(Array(colors.prefix(3)), [kw, kw, kw])                       // "let"
        XCTAssertEqual(colors.filter { $0 == str }.count, 3)                       // "s" with its quotes
        XCTAssertEqual(colors.filter { $0 == comment }.count, 6)                   // "// note" without the space
        XCTAssertTrue(colors.contains(theme.text))                                 // "x" is plain
        // Dark appearance uses the dark palette.
        let dark = EditorView.Theme.current(dark: true)
        XCTAssertEqual(glyphColors(v, dark).first, dark.syntax[Int(HighlightKind.keyword.rawValue)])
        XCTAssertNotEqual(dark.syntax[Int(HighlightKind.keyword.rawValue)], kw)
    }

    func testTypingRecolorsAfterReparse() throws {
        let v = try makeView("x\n", syntax: .python)
        waitForTree(v)
        v.buffer.setCaret(0)
        v.insertText("# ", replacementRange: NSRange(location: NSNotFound, length: 0))
        v.renderFrame()                       // the frame after the keystroke edits the tree and starts the reparse
        waitForTree(v)
        let theme = EditorView.Theme.current(dark: false)
        let comment = theme.syntax[Int(HighlightKind.comment.rawValue)]
        XCTAssertEqual(glyphColors(v, theme), [comment, comment])                  // "#" and "x"; spaces draw nothing
    }

    func testPlainTextAndLongLinesAreNotHighlighted() throws {
        let theme = EditorView.Theme.current(dark: false)
        let plain = try makeView("let x = 1\n", syntax: nil)
        XCTAssertNil(plain.document.highlighter)
        XCTAssertTrue(glyphColors(plain, theme).allSatisfy { $0 == theme.text })
        // A line over 10 KB stays plain; the short line after it is highlighted.
        let long = "let a = [" + String(repeating: "1, ", count: Highlighter.lineLimit / 3) + "1]"
        let v = try makeView(long + "\nlet b = 2\n", syntax: .swift)
        waitForTree(v)
        XCTAssertNil((v.highlightReader())?.kinds(line: 0, end: long.utf8.count))
        XCTAssertNotNil((v.highlightReader())?.kinds(line: long.utf8.count + 1, end: long.utf8.count + 10))
        XCTAssertTrue(glyphColors(v, theme).prefix(3).allSatisfy { $0 == theme.text })
    }

    func testSizeThreshold() throws {
        let doc = Document()
        doc.buffer.replace(0..<0, with: [UInt8](repeating: 0x20, count: Highlighter.sizeLimit + 1))
        doc.syntaxOverride = .some(.json)
        XCTAssertNil(doc.highlighter)
        doc.buffer.replace(0..<doc.tree.byteCount, with: Array("{}".utf8))
        XCTAssertNotNil(doc.highlighter)
    }

    func testDetectionFromFileName() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let py = dir.appendingPathComponent("tool.py"), script = dir.appendingPathComponent("run")
        try Data("print(1)\n".utf8).write(to: py)
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: script)
        let a = try Document(url: py), b = try Document(url: script)
        defer { a.close(); b.close() }
        XCTAssertEqual(a.syntax, .python)
        XCTAssertEqual(b.syntax, .shell)
        a.syntaxOverride = .some(nil)
        XCTAssertNil(a.syntax)
        XCTAssertNil(a.highlighter)
        a.syntaxOverride = nil
        XCTAssertEqual(a.highlighter?.language, .python)
    }

    func testDroppedTreeIsReparsed() throws {
        let v = try makeView("let x = 1\n", syntax: .swift)
        waitForTree(v)
        let doc = v.document
        doc.dropHighlighting()
        XCTAssertFalse(doc.highlighter!.hasTree)
        v.renderFrame()                       // the next frame asks for a new parse
        waitForTree(v)
        XCTAssertTrue(doc.highlighter!.hasTree)
    }

    func testMinimapUsesSyntaxColors() throws {
        let v = try makeView((0..<50).map { "let v\($0) = \"text\" // c" }.joined(separator: "\n"), syntax: .swift)
        v.showMinimap = true
        v.layoutSubtreeIfNeeded()
        waitForTree(v)
        let theme = EditorView.Theme.current(dark: false)
        let colors = Set(v.buildQuads(theme: theme).filter { $0.kind == 0 }.map(\.color))
        for k in [HighlightKind.keyword, .string, .comment] {
            XCTAssertTrue(colors.contains(theme.minimapSyntax[Int(k.rawValue)]), "\(k)")
        }
    }
}
