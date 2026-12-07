import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

@MainActor
final class EditorViewTests: XCTestCase {
    func makeView(_ text: String, size: NSSize = NSSize(width: 600, height: 400)) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(0)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        return view
    }

    func text(_ v: EditorView) -> String { String(decoding: v.tree.copyBytes(0..<v.tree.byteCount), as: UTF8.self) }

    /// 0.1.0 regression: AppKit never asks this CAMetalLayer-backed view to draw on screen, so typing changed the
    /// text but nothing was drawn. Marking the view dirty must draw a frame by itself, one per run-loop pass.
    func testTypingDrawsAFrameWithoutAnAppKitDisplayPass() throws {
        let v = try makeView("abc")
        let before = EditorView.framesEncoded
        v.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        v.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        RunLoop.main.run(until: Date() + 0.2)
        XCTAssertEqual(EditorView.framesEncoded, before + 1)
    }

    func testLineNumberGutter() throws {
        let v = try makeView((1...1500).map { "line \($0)" }.joined(separator: "\n"))
        let theme = EditorView.Theme.current(dark: true)
        let plain = v.buildQuads(theme: theme).count
        XCTAssertEqual(v.gutterWidth, 0)
        XCTAssertEqual(v.textInset, EditorView.textPadding)
        v.showLineNumbers = true
        let numbered = v.buildQuads(theme: theme).count
        XCTAssertEqual(v.gutterWidth, 5 * v.style.advance + EditorView.textPadding)   // 4 digits and a space
        XCTAssertEqual(v.textInset, v.gutterWidth + EditorView.textPadding)
        // Every visible row gets its number: "1".."9" one glyph, "10".. two, plus the gutter background.
        XCTAssertGreaterThan(numbered, plain + v.rows.count)
        // A point just right of the gutter is in the text: column 2 of line 3; one in the gutter is the line start.
        XCTAssertEqual(v.byteOffset(at: NSPoint(x: v.textInset + v.style.advance * 2 + 1, y: v.style.rowHeight * 2.5)),
                       v.tree.lineStart(2) + 2)
        XCTAssertEqual(v.byteOffset(at: NSPoint(x: 4, y: v.style.rowHeight * 2.5)), v.tree.lineStart(2))
        v.showLineNumbers = false
        XCTAssertEqual(v.gutterWidth, 0)
    }

    func testScrollerHiddenWhileTheDocumentFits() throws {
        let v = try makeView("one\ntwo")
        let scroller = try XCTUnwrap(v.subviews.compactMap { $0 as? NSScroller }.first)
        XCTAssertTrue(scroller.isHidden)
        v.buffer.setCaret(v.tree.byteCount)
        v.insertText(String(repeating: "\nmore", count: 100), replacementRange: NSRange(location: NSNotFound, length: 0))
        v.renderFrame()
        XCTAssertFalse(scroller.isHidden)
    }

    func makeWrapped(_ text: String, width: CGFloat = 300) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(0)
        doc.softWrapOverride = true
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        return view
    }

    func testSoftWrapBreaksAfterSpaces() throws {
        let line = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let v = try makeWrapped(line + "\nshort")
        let wrapped = v.rows.prefix { !$0.endsLine }
        XCTAssertGreaterThan(wrapped.count, 2)
        XCTAssertTrue(v.rows[0].startsLine)
        XCTAssertFalse(v.rows[1].startsLine)
        for r in v.rows.dropFirst().prefix(wrapped.count) {
            XCTAssertEqual(v.tree.byte(at: r.lineStart - 1), UInt8(ascii: " "))      // broken after a space
        }
        for r in wrapped {
            let text = String(decoding: v.tree.copyBytes(r.lineStart..<r.lineEnd), as: UTF8.self)
            XCTAssertLessThanOrEqual(CGFloat(text.trimmingCharacters(in: .whitespaces).count) * v.style.advance, v.wrapWidth + 0.5)
        }
        let last = v.rows[wrapped.count]
        XCTAssertTrue(last.endsLine)
        XCTAssertEqual(last.next, v.tree.byteCount - 5)
        XCTAssertTrue(v.rows[wrapped.count + 1].startsLine)
        XCTAssertEqual(v.scrollX, 0)
    }

    func testSoftWrapScrollsAndMovesByRows() throws {
        let line = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let v = try makeWrapped(line + "\nshort")
        let second = v.rows[1].lineStart
        v.buffer.setCaret(2)
        v.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(v.buffer.selection.head, second + 2)          // same column, next row of the same line
        v.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(v.buffer.selection.head, 2)
        v.scroll(by: CGSize(width: 0, height: v.style.rowHeight))
        XCTAssertEqual(v.anchor, second)
        v.scroll(by: CGSize(width: 0, height: -v.style.rowHeight))
        XCTAssertEqual(v.anchor, 0)
        // A click at the far right of a wrapped row stays on that row.
        XCTAssertLessThan(try XCTUnwrap(v.byteOffset(at: NSPoint(x: v.textRight - 1, y: v.style.rowHeight / 2))), second)
    }

    /// Crash in 0.2.1: line numbers in a font no glyph had used yet (an empty document at launch) indexed the
    /// shaper's font list as it was before the digits were shaped.
    func testLineNumbersInAFontNotYetUsed() throws {
        Preferences.editorFontFamily = "Courier"
        let v = try makeView("")
        v.showLineNumbers = true
        v.renderFrame()
        XCTAssertTrue(v.shaper.fonts.contains { (CTFontCopyFamilyName($0) as String) == "Courier" })
        Preferences.editorFontFamily = nil
        RunLoop.main.run(until: Date() + 0.1)      // frames this scheduled draw now, not in the next test
    }

    func testSoftWrapNumbersLinesOnceAndTurnsOff() throws {
        let line = (0..<60).map { "word\($0)" }.joined(separator: " ")
        let v = try makeWrapped(line + "\nshort")
        v.showLineNumbers = true
        let theme = EditorView.Theme.current(dark: true)
        _ = v.buildQuads(theme: theme)
        XCTAssertGreaterThan(v.rows.count, 3)
        v.document.softWrapOverride = false
        v.updateWrapping()
        v.renderFrame()
        XCTAssertEqual(v.rows[0].next, v.tree.byteCount - 5)       // one row per line again
        XCTAssertTrue(v.rows.allSatisfy(\.endsLine))
    }

    func testLayoutRowsFollowLines() throws {
        let v = try makeView("one\r\ntwo\n\nthree")
        XCTAssertEqual(v.rows.map(\.lineStart), [0, 5, 9, 10])
        XCTAssertEqual(v.rows[0].lineEnd, 3)          // CR excluded from display
        XCTAssertNil(v.rows[3].next)
    }

    func testLongLineIsSegmentedAndOnlyVisibleSegmentsShaped() throws {
        let long = String(repeating: "x", count: EditorView.segmentBytes * 10 + 5)
        let v = try makeView(long + "\nshort")
        XCTAssertEqual(v.rows[0].segments.count, 1)     // only the first segment is under the viewport
        XCTAssertEqual(v.rows[0].segments[0].range.count, EditorView.segmentBytes)
        v.scroll(by: CGSize(width: CGFloat(EditorView.segmentBytes) * v.style.advance * 4.5, height: 0))
        v.renderFrame()
        let seg = try XCTUnwrap(v.rows[0].segments.first)
        XCTAssertEqual(seg.range.lowerBound, EditorView.segmentBytes * 4)
        XCTAssertLessThanOrEqual(v.rows[0].segments.count, 2)
    }

    func testSegmentsCutAtCodePointBoundaries() throws {
        let long = String(repeating: "é", count: EditorView.segmentBytes)   // 2 bytes each, odd offsets mid-character
        let v = try makeView("a" + long)
        let segs = v.segments(lineStart: 0, lineEnd: v.tree.byteCount, x0: 0, x1: CGFloat(EditorView.segmentBytes) * v.style.advance * 1.5)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].range.upperBound, segs[1].range.lowerBound)
        XCTAssertFalse(UTF8Util.isContinuation(v.tree.byte(at: segs[1].range.lowerBound)))
    }

    func testScrollIsByteAnchored() throws {
        let lines = (0..<1000).map { "line \($0)" }.joined(separator: "\n")
        let v = try makeView(lines)
        let rowH = v.style.rowHeight
        v.scroll(by: CGSize(width: 0, height: rowH * 10 + 3))
        XCTAssertEqual(v.anchor, v.tree.lineStart(10))
        XCTAssertEqual(v.yOffset, 3, accuracy: 0.001)
        v.scroll(by: CGSize(width: 0, height: -(rowH * 4 + 6)))
        XCTAssertEqual(v.anchor, v.tree.lineStart(5))
        XCTAssertEqual(v.yOffset, rowH - 3, accuracy: 0.001)
        v.scroll(by: CGSize(width: 0, height: -1e6))
        XCTAssertEqual(v.anchor, 0)
        XCTAssertEqual(v.yOffset, 0)
        v.scrollTo(offset: v.tree.byteCount)
        XCTAssertEqual(v.anchor, v.tree.lineStart(999))
    }

    func testTypingJustAboveTheViewKeepsAnchorAtLineStart() throws {
        let lines = (0..<200).map { "line \($0)" }.joined(separator: "\n")
        let v = try makeView(lines)
        v.scroll(by: CGSize(width: 0, height: v.style.rowHeight * 10))
        let top = v.anchor
        v.buffer.setCaret(top - 1)                   // end of line 9, just above the view
        v.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(v.anchor, v.tree.lineStart(9))
        XCTAssertEqual(v.rows.first?.lineStart, v.tree.lineStart(9))
    }

    func testTypingThroughTextInputClient() throws {
        let v = try makeView("ac")
        v.buffer.setCaret(1)
        v.insertText("b", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text(v), "abc")
        XCTAssertEqual(v.selectedRange(), NSRange(location: 2, length: 0))
        v.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        v.doCommand(by: #selector(NSResponder.moveLeft(_:)))
        v.insertText("Z", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text(v), "Zac")
    }

    func testMarkedTextCompositionLikeJapaneseIME() throws {
        let v = try makeView("[]")
        v.buffer.setCaret(1)
        // Typing "nihon" in romaji then converting, as the Japanese IME drives it.
        v.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(v.hasMarkedText())
        XCTAssertEqual(v.markedRange(), NSRange(location: 1, length: 1))
        v.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text(v), "[にほん]")
        XCTAssertEqual(v.markedRange(), NSRange(location: 1, length: 3))
        XCTAssertEqual(v.selectedRange(), NSRange(location: 4, length: 0))
        v.setMarkedText("日本", selectedRange: NSRange(location: 0, length: 2), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(v.selectedRange(), NSRange(location: 1, length: 2))
        v.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(v.hasMarkedText())
        XCTAssertEqual(text(v), "[日本]")
        XCTAssertEqual(v.selectedRange(), NSRange(location: 3, length: 0))
        XCTAssertEqual(v.attributedSubstring(forProposedRange: NSRange(location: 1, length: 2), actualRange: nil)?.string, "日本")
    }

    func testInputWindowSlidesInLargeDocument() throws {
        let body = String(repeating: "abcdefghij\n", count: 5000)   // 55 KB
        let v = try makeView(body + "😀end")
        v.buffer.setCaret(v.tree.byteCount)
        let w = v.inputWindow()
        XCTAssertLessThanOrEqual(w.range.count, EditorView.inputWindowRadius * 2)
        XCTAssertEqual(w.range.upperBound, v.tree.byteCount)
        let sel = v.selectedRange()
        XCTAssertEqual(sel.location, w.length)
        // Emoji is two UTF-16 units but four bytes.
        XCTAssertEqual(v.attributedSubstring(forProposedRange: NSRange(location: w.length - 5, length: 2), actualRange: nil)?.string, "😀")
    }

    func testVerticalMovementKeepsGoalColumn() throws {
        let v = try makeView("abcdef\nab\nabcdef")
        v.buffer.setCaret(5)
        v.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(v.buffer.selection.head, 9)           // clamped to end of "ab"
        v.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(v.buffer.selection.head, 15)          // back to column 5
        v.doCommand(by: #selector(NSResponder.moveToBeginningOfLine(_:)))
        XCTAssertEqual(v.buffer.selection.head, 10)
    }

    func testAccessibilityLines() throws {
        let v = try makeView("one\ntwo\nthree")
        v.buffer.setCaret(5)
        XCTAssertEqual(v.accessibilityRole(), .textArea)
        XCTAssertEqual(v.accessibilityInsertionPointLineNumber(), 1)
        XCTAssertEqual(v.accessibilityRange(forLine: 2), NSRange(location: 8, length: 5))
        XCTAssertEqual(v.accessibilityString(for: NSRange(location: 4, length: 3)), "two")
    }
}

@MainActor
final class RenderingTests: XCTestCase {
    func testShelfPacker() {
        var p = ShelfPacker(width: 100, height: 30)
        XCTAssertEqual(p.pack(40, 10).map { [$0.0, $0.1] }, [0, 0])
        XCTAssertEqual(p.pack(40, 10).map { [$0.0, $0.1] }, [41, 0])
        XCTAssertEqual(p.pack(40, 10).map { [$0.0, $0.1] }, [0, 11])     // first shelf full
        XCTAssertEqual(p.pack(10, 20).map { [$0.0, $0.1] }, nil)          // no height left
    }

    func testPackColor() {
        XCTAssertEqual(packColor(1, 0, 0), 0xFF00_00FF)
        XCTAssertEqual(packColor(0, 0, 1, 0), 0x00FF_0000)
    }

    func testAtlasRasterizesGlyphsAndColorEmoji() throws {
        let r = try XCTUnwrap(Renderer.shared)
        let shaper = LineShaper(style: TextStyle(scale: 2))
        let line = shaper.shape(Array("A 😀".utf8))
        XCTAssertEqual(line.glyphs.count, 3)
        var kinds: [Bool] = []
        for g in line.glyphs {
            let e = r.atlas.entry(.init(font: g.font, glyph: g.glyph, phase: 0, scale: 2), font: shaper.fonts[Int(g.font)],
                                  isColorFont: shaper.fontIsColor[Int(g.font)], scale: 2)
            kinds.append(e.isColor)
            if g.glyph == line.glyphs[1].glyph { XCTAssertTrue(e.isEmpty) }   // space
            else { XCTAssertGreaterThan(e.width, 0) }
        }
        XCTAssertEqual(kinds, [false, false, true])
    }

    func testShapeKeyComparesBytes() {
        let a = Array("0123456789abcdefXYZ".utf8)                  // not a multiple of 8: the tail counts
        var b = a; b[b.count - 1] = UInt8(ascii: "Q")
        var c = a; c[3] = UInt8(ascii: "!")
        XCTAssertEqual(ShapeKey(a), ShapeKey(Array(a)))
        XCTAssertNotEqual(ShapeKey(a), ShapeKey(b))
        XCTAssertNotEqual(ShapeKey(a), ShapeKey(c))
        XCTAssertNotEqual(ShapeKey(a).hash, ShapeKey(b).hash)
        XCTAssertEqual(ShapeKey([]), ShapeKey([]))
        XCTAssertNotEqual(ShapeKey([0]), ShapeKey([]))
    }

    func testShapingCacheReusesLines() {
        let shaper = LineShaper(style: TextStyle(scale: 2))
        shaper.beginFrame()
        let a = shaper.shape(Array("hello".utf8))
        let b = shaper.shape(Array("hello".utf8))
        XCTAssertTrue(a === b)
        XCTAssertEqual(shaper.shapedThisFrame, 1)
        XCTAssertEqual(a.byteOffset(atX: a.caretX(3)), 3)
    }
}
