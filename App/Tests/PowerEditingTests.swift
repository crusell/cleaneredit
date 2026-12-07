import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

/// Phase 4: multiple cursors, regex find/replace, command palette, go to line, minimap.
@MainActor
final class MultiCursorViewTests: XCTestCase {
    func makeView(_ text: String, size: NSSize = NSSize(width: 700, height: 400)) throws -> EditorView {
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
    func carets(_ v: EditorView) -> [Int] { v.buffer.selections.all.map(\.head) }
    static let none = NSRange(location: NSNotFound, length: 0)

    func wait(_ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testTypingDeletingAndMovingAtEveryCursor() throws {
        let v = try makeView("one\ntwo\nthree")
        v.buffer.setSelections([Selection(caret: 0), Selection(caret: 4), Selection(caret: 8)], primary: 0)
        v.insertText("> ", replacementRange: Self.none)
        XCTAssertEqual(text(v), "> one\n> two\n> three")
        v.moveToEndOfLine(nil)
        v.insertText(";", replacementRange: Self.none)
        XCTAssertEqual(text(v), "> one;\n> two;\n> three;")
        v.deleteWordBackward(nil)
        XCTAssertEqual(text(v), "> \n> \n> ")             // like NSTextView: the punctuation and the word
        v.undo(nil); v.undo(nil)
        XCTAssertEqual(text(v), "> one\n> two\n> three")
        v.renderFrame()                                  // secondary carets drawn as quads
        v.cancelOperation(nil)                           // Esc: one cursor again
        XCTAssertFalse(v.buffer.hasMultipleSelections)
    }

    func testVerticalMovesKeepColumns() throws {
        let v = try makeView("abcd\nab\nabcdef")
        v.buffer.setSelections([Selection(caret: 3), Selection(caret: 12)], primary: 0)
        v.moveDown(nil)
        XCTAssertEqual(carets(v), [7, 14])              // "ab" is shorter: line end; last line: document end
        v.addCursorAbove(nil)
        XCTAssertEqual(v.buffer.selections.count, 3)
    }

    /// PLAN 3.5: composition happens at the primary cursor and is mirrored to the others on commit.
    func testInputMethodCommitIsMirrored() throws {
        let v = try makeView("a\nb\n")
        v.buffer.setSelections([Selection(caret: 1), Selection(caret: 3)], primary: 1)
        v.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: Self.none)
        XCTAssertEqual(text(v), "a\nbに\n")
        XCTAssertNotNil(v.markedBytes)
        v.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0), replacementRange: Self.none)
        XCTAssertEqual(text(v), "a\nb日本\n")
        v.insertText("日本", replacementRange: Self.none)
        XCTAssertNil(v.markedBytes)
        XCTAssertEqual(text(v), "a日本\nb日本\n")
        XCTAssertEqual(carets(v), [7, 15])
        // Press-and-hold accent: replaces the character before each caret.
        v.insertText("e", replacementRange: Self.none)
        v.insertText("é", replacementRange: NSRange(location: v.selectedRange().location - 1, length: 1))
        XCTAssertEqual(text(v), "a日本é\nb日本é\n")
    }

    func testSplitIntoLinesAndClipboard() throws {
        let v = try makeView("a1\nb2\nc3")
        v.buffer.selection = Selection(anchor: 0, head: 8)
        v.splitSelectionIntoLines(nil)
        XCTAssertEqual(v.buffer.selections.all.map(\.range), [0..<2, 3..<5, 6..<8])
        v.copy(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "a1\nb2\nc3")
        v.moveToBeginningOfLine(nil)
        v.paste(nil)                                     // one pasted line per cursor
        XCTAssertEqual(text(v), "a1a1\nb2b2\nc3c3")
    }

    func testAddNextAndAllOccurrences() throws {
        let v = try makeView("foo bar foo baz foo")
        v.addNextOccurrence(nil)                         // first: select the word
        XCTAssertEqual(v.buffer.selection.range, 0..<3)
        v.addNextOccurrence(nil)
        wait { v.buffer.selections.count == 2 }
        XCTAssertEqual(v.buffer.selections.all.map(\.range), [0..<3, 8..<11])
        v.buffer.setCaret(1)
        v.selectAllOccurrences(nil)
        wait { v.buffer.selections.count == 3 }
        v.insertText("x", replacementRange: Self.none)
        XCTAssertEqual(text(v), "x bar x baz x")
    }

    func testCommandClickAddsCursorAndOptionDragSelectsColumns() throws {
        let v = try makeView("abcdef\nabcdef\nabcdef")
        let rowH = v.style.rowHeight, adv = v.style.advance
        func point(_ col: CGFloat, _ row: CGFloat) -> NSPoint {
            v.convert(NSPoint(x: v.textInset + adv * col + 1, y: rowH * row + rowH / 2), to: nil)
        }
        func event(_ type: NSEvent.EventType, _ p: NSPoint, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                               eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let window = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = v
        v.mouseDown(with: event(.leftMouseDown, point(1, 0), []))
        v.mouseDown(with: event(.leftMouseDown, point(3, 1), .command))
        XCTAssertEqual(carets(v), [1, 10])
        v.mouseDown(with: event(.leftMouseDown, point(1, 0), .option))
        v.mouseDragged(with: event(.leftMouseDragged, point(4, 2), .option))
        XCTAssertEqual(v.buffer.selections.all.map(\.range), [1..<4, 8..<11, 15..<18])
    }

    func testMinimapDrawsAndJumps() throws {
        let lines = (0..<20_000).map { "line \($0) some words here" }.joined(separator: "\n")
        let v = try makeView(lines, size: NSSize(width: 900, height: 500))
        v.showMinimap = true
        v.layoutSubtreeIfNeeded()
        v.renderFrame()
        XCTAssertEqual(v.minimapWidth, Minimap.width)
        XCTAssertLessThan(v.textWidth, 900 - Minimap.width)
        XCTAssertEqual(v.minimap.firstLine, 0)
        // Proportional scrolling: in the middle of the document the strip starts above the viewport.
        v.scrollTo(offset: v.tree.lineStart(10_000))
        v.renderFrame()
        XCTAssertEqual(v.minimap.topLine, 10_000)
        XCTAssertLessThan(v.minimap.firstLine, 10_000)
        XCTAssertGreaterThan(v.minimap.firstLine, 10_000 - v.minimap.capacity(v))
        // A click on the strip centers that line.
        let r = v.minimapRect
        let target = v.minimap.line(at: NSPoint(x: r.midX, y: 100), in: v)
        let window = NSWindow(contentRect: v.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = v
        v.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: v.convert(NSPoint(x: r.midX, y: 100), to: nil),
                                             modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1)!)
        v.renderFrame()
        let top = v.tree.newlines(before: v.anchor)
        XCTAssertEqual(top + Int(v.bounds.height / v.style.rowHeight / 2), target, accuracy: 2)

        // Dragging moves the viewport box with the pointer, like a scroller knob.
        func drag(_ type: NSEvent.EventType, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: v.convert(NSPoint(x: r.midX, y: y), to: nil), modifierFlags: [],
                               timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let box = v.minimap.box(v)
        let grabY = box.y + box.height / 2
        v.mouseDown(with: drag(.leftMouseDown, grabY))
        XCTAssertEqual(v.minimap.box(v).y, box.y, accuracy: 0.01, "grabbing the box does not move it")
        for dy in stride(from: CGFloat(10), through: 60, by: 10) {
            v.mouseDragged(with: drag(.leftMouseDragged, grabY + dy))
            XCTAssertEqual(v.minimap.box(v).y, box.y + dy, accuracy: Minimap.linePixels / v.scale)  // one strip line (2 pt on a 1x screen)
        }
        XCTAssertGreaterThan(v.tree.newlines(before: v.anchor), top)
        // Past the bottom: the end of the document.
        v.mouseDragged(with: drag(.leftMouseDragged, v.bounds.height + 200))
        v.renderFrame()
        XCTAssertEqual(v.tree.newlines(before: v.anchor), 20_000 - Int(v.bounds.height / v.style.rowHeight), accuracy: 1)
        v.mouseDragged(with: drag(.leftMouseDragged, -200))
        XCTAssertEqual(v.anchor, 0)
        v.showMinimap = false
        XCTAssertEqual(v.minimapWidth, 0)
    }
}

@MainActor
final class FindReplacePaletteTests: XCTestCase {
    var dir: URL!
    var wc: MainWindowController!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("p4-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Document.buffersOverride = dir.appendingPathComponent("buffers")
        wc = try XCTUnwrap(MainWindowController.make())
    }

    override func tearDown() async throws {
        for t in wc.tabs { t.close() }                  // edited documents: no save prompt
        wc.window?.orderOut(nil)
        Document.buffersOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func open(_ name: String, _ s: String) throws -> Document {
        let url = dir.appendingPathComponent(name)
        try Data(s.utf8).write(to: url)
        wc.add(Tab(url: url), activate: true)
        return try XCTUnwrap(wc.activeDocument)
    }

    func text(_ d: Document) -> String { String(decoding: d.tree.copyBytes(0..<d.tree.byteCount), as: UTF8.self) }

    func wait(_ cond: () -> Bool) {
        let deadline = Date().addingTimeInterval(20)
        while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func search(_ pattern: String, regex: Bool) {
        wc.showFindBar(nil)
        wc.findBar.regexButton.state = regex ? .on : .off
        wc.findBar.caseButton.state = .on
        wc.findBar.field.stringValue = pattern
        wc.findBar.onChange?()
    }

    func testRegexFindReplaceAndReplaceAll() throws {
        let doc = try open("r.txt", "id=1 id=22 x=3 id=333")
        search(#"id=(\d+)"#, regex: true)
        wait { wc.findBar.countLabel.stringValue == "3 matches" }
        XCTAssertEqual(wc.findBar.countLabel.stringValue, "3 matches")
        wait { doc.buffer.selection.range == 0..<4 }
        wc.showFindAndReplace(nil)
        XCTAssertTrue(wc.findBar.isReplaceVisible)
        wc.findBar.replaceField.stringValue = "<$1>"
        wc.replace(nil)                                   // replaces the selected match, selects the next
        XCTAssertEqual(text(doc), "<1> id=22 x=3 id=333")
        wait { doc.buffer.selection.range == 4..<9 }
        wc.replaceAll(nil)
        wait { wc.findBar.countLabel.stringValue.hasPrefix("Replaced") }
        XCTAssertEqual(wc.findBar.countLabel.stringValue, "Replaced 2")
        XCTAssertEqual(text(doc), "<1> <22> x=3 <333>")
        XCTAssertEqual(doc.buffer.undoName, "Replace All")
        wc.editorView.undo(nil)
        XCTAssertEqual(text(doc), "<1> id=22 x=3 id=333")
    }

    /// Replace leaves a caret right before the next match: Find Next must not step over it.
    func testReplaceDoesNotSkipAdjacentMatch() throws {
        let doc = try open("adj.txt", "aaaa")
        search("a", regex: false)
        wait { doc.buffer.selection.range == 0..<1 }
        wc.showFindAndReplace(nil)
        wc.findBar.replaceField.stringValue = "b"
        wc.replace(nil)
        XCTAssertEqual(text(doc), "baaa")
        wait { doc.buffer.selection.range == 1..<2 }
        XCTAssertEqual(doc.buffer.selection.range, 1..<2)
    }

    func testInvalidAndPathologicalPatternsAreReported() throws {
        _ = try open("p.txt", String(repeating: String(repeating: "a", count: 40) + "!\n", count: 2000))
        search("(a", regex: true)
        XCTAssertTrue(wc.findBar.countLabel.stringValue.hasPrefix("Invalid pattern"))
        // A pathological pattern is stopped by the limit; the main thread keeps running meanwhile.
        var ticks = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { ticks += 1 } }
        defer { timer.invalidate() }
        search("(a+)+$", regex: true)
        wait { wc.findBar.countLabel.stringValue == "Pattern too expensive" }
        XCTAssertEqual(wc.findBar.countLabel.stringValue, "Pattern too expensive")
        XCTAssertGreaterThan(ticks, 0)
        XCTAssertNil(wc.editorView.findHighlight.flatMap { $0.matches(in: wc.activeDocument!.tree, ranges: [0..<100]) })
    }

    /// Above 100k matches Replace All streams the result (here into memory: the document is small); still one step.
    func testReplaceAllAboveThresholdIsOneUndoStep() throws {
        let doc = try open("many.txt", String(repeating: "ab\n", count: 150_000))
        search("b", regex: false)
        wc.showFindAndReplace(nil)
        wc.findBar.replaceField.stringValue = "xy"
        wc.replaceAll(nil)
        XCTAssertFalse(doc.isEditable)                       // read-only while it runs
        wait { wc.findBar.countLabel.stringValue.hasPrefix("Replaced") }
        XCTAssertEqual(wc.findBar.countLabel.stringValue, "Replaced 150000")
        XCTAssertTrue(doc.isEditable)
        XCTAssertEqual(doc.tree.byteCount, 150_000 * 4)
        XCTAssertTrue(doc.tree.newlinesKnown)
        XCTAssertEqual(doc.buffer.undoStack.count, 1)
        doc.buffer.undo()
        XCTAssertEqual(text(doc), String(repeating: "ab\n", count: 150_000))
    }

    func testSelectAllMatchesMakesCursors() throws {
        let doc = try open("s.txt", "x1 x2 y3 x4")
        search(#"x\d"#, regex: true)
        wc.selectAllMatches(nil)
        wait { doc.buffer.selections.count == 3 }
        XCTAssertEqual(doc.buffer.selections.all.map(\.range), [0..<2, 3..<5, 9..<11])
    }

    func testClickOutsidePaletteClosesIt() throws {
        _ = try open("a.txt", "abc")
        wc.showCommandPalette(nil)
        let palette = try XCTUnwrap(wc.window?.contentView?.subviews.compactMap { $0 as? CommandPalette }.first)
        func click(_ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                               windowNumber: wc.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        wc.closePaletteIfOutside(click(NSPoint(x: palette.frame.midX, y: palette.frame.midY)))
        XCTAssertTrue(wc.isPaletteVisible)
        wc.closePaletteIfOutside(click(NSPoint(x: 5, y: 5)))
        XCTAssertFalse(wc.isPaletteVisible)
    }

    func testPaletteGoToLineCommandsAndTabs() throws {
        let doc = try open("lines.txt", (1...100).map { "line \($0)" }.joined(separator: "\n"))
        wait { doc.tree.newlinesKnown }
        wc.goToLine(nil)
        XCTAssertTrue(wc.isPaletteVisible)
        let palette = try XCTUnwrap(wc.window?.contentView?.subviews.compactMap { $0 as? CommandPalette }.first)
        palette.field.stringValue = ":42:3"
        palette.update()
        palette.runSelected()
        XCTAssertFalse(wc.isPaletteVisible)
        XCTAssertEqual(doc.buffer.selection.head, doc.tree.lineStart(41) + 2)

        // Menu commands are found by fuzzy match and run through the responder chain.
        let before = wc.editorView.showMinimap
        wc.showCommandPalette(nil)
        palette.field.stringValue = "shmini"
        palette.update()
        XCTAssertEqual(palette.items.first?.title, "Show Minimap")
        palette.runSelected()
        XCTAssertEqual(wc.editorView.showMinimap, !before)
        wc.toggleMinimap(nil)

        _ = try open("other.md", "# Top\ntext\n## Second\n")
        wc.showCommandPalette(nil)
        palette.field.stringValue = "#sec"
        palette.update()
        XCTAssertEqual(palette.items.first?.title, "  Second")
        palette.runSelected()
        XCTAssertEqual(wc.activeDocument?.buffer.selection.head, 11)
        wc.showCommandPalette(nil)
        palette.field.stringValue = "tab lines"
        palette.update()
        XCTAssertEqual(palette.items.first?.title, "Tab: lines.txt")
        palette.runSelected()
        XCTAssertEqual(wc.activeTab?.title, "lines.txt")
    }
}
