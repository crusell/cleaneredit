import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

/// Phase 1 app tests: open/save through the real Document path (atomic replace), tabs, find, editing commands.
@MainActor
final class DocumentTests: XCTestCase {
    var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("doc-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func write(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func bytes(_ url: URL) throws -> [UInt8] { Array(try Data(contentsOf: url)) }
    func text(_ d: Document) -> String { String(decoding: d.tree.copyBytes(0..<d.tree.byteCount), as: UTF8.self) }

    func utf16(_ s: String, bigEndian: Bool) -> [UInt8] {
        var out: [UInt8] = bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
        for u in s.utf16 { out += bigEndian ? [UInt8(u >> 8), UInt8(u & 0xFF)] : [UInt8(u & 0xFF), UInt8(u >> 8)] }
        return out
    }

    /// The Phase 1 exit criterion through the app's own open and atomic save (itemReplacementDirectory +
    /// replaceItemAt): every corpus file is byte-identical after open and save, with no edits.
    func testCorpusOpensAndSavesByteIdentical() throws {
        var invalid = Array("ok é ".utf8) + [0xFF, 0xC0, 0xAF, 0xED, 0xA0, 0x80, 0x0A]
        invalid += Array("日本\n".utf8)
        let corpus: [(String, [UInt8], String)] = [
            ("utf8.txt", Array("héllo 😀\nworld\n".utf8), "UTF-8"),
            ("bom.txt", [0xEF, 0xBB, 0xBF] + Array("bom\r\n".utf8), "UTF-8 with BOM"),
            ("le.txt", utf16("UTF-16 LE ✓\r\nline\r\n", bigEndian: false), "UTF-16 LE with BOM"),
            ("be.txt", utf16("UTF-16 BE 😀\n", bigEndian: true), "UTF-16 BE with BOM"),
            ("latin1.txt", [0x43, 0x61, 0x66, 0xE9, 0x0A, 0xC5, 0x0A], "Windows-1252"),
            ("crlf.txt", Array("a\r\nb\r\n".utf8), "UTF-8"),
            ("mixed.txt", Array("a\nb\r\nc\rd".utf8), "UTF-8"),
            ("invalid.txt", invalid, "UTF-8"),
        ]
        for (name, data, encodingName) in corpus {
            let url = try write(name, data)
            let doc = try Document(url: url)
            XCTAssertEqual(doc.encoding.displayName, encodingName, name)
            try doc.save()
            XCTAssertEqual(try bytes(url), data, "\(name) changed on save")
            XCTAssertFalse(doc.isDirty)
            doc.close()
        }
    }

    func testEditAndSaveKeepsEncodingAndLineEndings() throws {
        let url = try write("edit.txt", utf16("one\r\ntwo\r\n", bigEndian: false))
        let doc = try Document(url: url)
        XCTAssertEqual(doc.newlineStyle, .crlf)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        doc.buffer.setCaret(3)
        view.insertNewline(nil)
        view.insertText("new", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(doc.isDirty)
        try doc.save()
        XCTAssertEqual(try bytes(url), utf16("one\r\nnew\r\ntwo\r\n", bigEndian: false))
        XCTAssertFalse(doc.isDirty)
        view.undo(nil)                       // "new"
        view.undo(nil)                       // the line break (a new line ends a typing run)
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(text(doc), "one\r\ntwo\r\n")
        doc.close()
    }

    func testSaveKeepsPermissionsAndSymlinks() throws {
        let url = try write("perm.txt", Array("x".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let doc = try Document(url: link)
        doc.buffer.replace(0..<0, with: Array("y".utf8))
        try doc.save()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), url.path)
        XCTAssertEqual(try bytes(url), Array("yx".utf8))
        doc.close()
    }

    func testSaveAsAndUntitled() throws {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array("fresh".utf8))
        let target = dir.appendingPathComponent("new.txt")
        try doc.save(to: target)
        XCTAssertEqual(try bytes(target), Array("fresh".utf8))
        XCTAssertEqual(doc.url, target)
        XCTAssertFalse(doc.isDirty)
        XCTAssertTrue(NSDocumentController.shared.recentDocumentURLs.contains { $0.standardizedFileURL == target.standardizedFileURL })
        doc.close()
    }

    func testUnrepresentableSaveFailsAndKeepsFile() throws {
        let url = try write("cp.txt", [0x43, 0x61, 0x66, 0xE9])
        let doc = try Document(url: url)
        doc.buffer.replace(0..<0, with: Array("日本".utf8))
        XCTAssertThrowsError(try doc.save()) { e in XCTAssertEqual((e as? DocumentError)?.unrepresentableOffset, 0) }
        XCTAssertEqual(try bytes(url), [0x43, 0x61, 0x66, 0xE9])
        try doc.save(encoding: .utf8)
        XCTAssertEqual(try bytes(url), Array("日本Café".utf8))
        doc.close()
    }

    func testReopenWithEncodingIsUndoable() throws {
        let url = try write("enc.txt", [0x93, 0x78, 0x94])
        let doc = try Document(url: url)
        XCTAssertEqual(text(doc), "“x”")
        try doc.reload(encoding: .isoLatin1)
        XCTAssertEqual(doc.encoding.encoding, .isoLatin1)
        XCTAssertEqual(doc.tree.copyBytes(0..<doc.tree.byteCount), [0xC2, 0x93, 0x78, 0xC2, 0x94])
        XCTAssertFalse(doc.isDirty)
        doc.undo()
        XCTAssertEqual(text(doc), "“x”")
        XCTAssertEqual(doc.encoding.encoding, .windows1252)      // undo restores the encoding with the text
        doc.redo()
        XCTAssertEqual(doc.encoding.encoding, .isoLatin1)
        doc.close()
    }

    func testNULFileIsReadOnly() throws {
        let doc = try Document(url: try write("bin.dat", [0x41, 0x00, 0x42]))
        XCTAssertTrue(doc.isReadOnly)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.deleteForward(nil)
        XCTAssertEqual(doc.tree.byteCount, 3)
        XCTAssertFalse(doc.isDirty)
        doc.close()
    }

    func testLargeFileIsClonedAndRoundTrips() throws {
        var data: [UInt8] = []
        let line = Array("large file line with ü\r\n".utf8)
        while data.count < ByteSource.smallFileLimit + 100 { data += line }
        let url = try write("big.txt", data)
        let doc = try Document(url: url)
        XCTAssertNotNil(doc.clonePath)
        XCTAssertTrue(doc.isLarge)
        try doc.save()
        XCTAssertEqual(try bytes(url), data)
        doc.close()
    }

    /// A coordinated write by someone else reaches the presenter; a clean document reloads.
    func testExternalChangeReloadsCleanDocument() throws {
        let url = try write("ext.txt", Array("before".utf8))
        let doc = try Document(url: url)
        var err: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &err) { u in
            try? Data("after!".utf8).write(to: u)
        }
        let deadline = Date().addingTimeInterval(5)
        while text(doc) != "after!" && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(text(doc), "after!")
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.buffer.undoName, "Reload")
        doc.close()
    }

    func testExternalChangeOnDirtyDocumentIsAConflict() throws {
        let url = try write("conflict.txt", Array("base".utf8))
        let doc = try Document(url: url)
        doc.buffer.replace(0..<0, with: Array("mine ".utf8))
        var err: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &err) { u in
            try? Data("theirs".utf8).write(to: u)
        }
        let deadline = Date().addingTimeInterval(5)
        while !doc.hasExternalConflict && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(doc.hasExternalConflict)
        XCTAssertEqual(text(doc), "mine base")
        doc.close()
    }
}

@MainActor
final class WindowTests: XCTestCase {
    var dir: URL!
    var wc: MainWindowController!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("win-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        wc = try XCTUnwrap(MainWindowController.make())
    }

    override func tearDown() async throws {
        for i in (0..<wc.tabs.count).reversed() { wc.closeTab(at: i) }
        try? FileManager.default.removeItem(at: dir)
    }

    func file(_ name: String, _ s: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(s.utf8).write(to: url)
        return url
    }

    func testTabsLoadLazilyAndReorder() throws {
        let urls = try ["a.txt", "b.txt", "c.txt"].map { try file($0, "text of \($0)") }
        for u in urls { wc.add(Tab(url: u), activate: false) }
        wc.activate(2)
        XCTAssertEqual(wc.tabs.map(\.isLoaded), [false, false, true])
        XCTAssertEqual(wc.window?.title, "c.txt")
        wc.activate(0)
        XCTAssertEqual(wc.tabs.map(\.isLoaded), [true, false, true])
        XCTAssertEqual(wc.index(of: urls[1]), 1)
        wc.moveTab(from: 0, to: 2)
        XCTAssertEqual(wc.tabs.map(\.title), ["b.txt", "c.txt", "a.txt"])
        XCTAssertEqual(wc.activeIndex, 2)
        wc.closeTab(at: 2)
        XCTAssertEqual(wc.tabs.count, 2)
        XCTAssertEqual(wc.activeTab?.title, "c.txt")
    }

    func testViewStateIsKeptPerTab() throws {
        let long = (0..<500).map { "line \($0)" }.joined(separator: "\n")
        wc.add(Tab(url: try file("long.txt", long)), activate: true)
        wc.editorView.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        wc.editorView.scroll(by: CGSize(width: 0, height: wc.editorView.style.rowHeight * 40))
        let anchor = wc.editorView.anchor
        XCTAssertGreaterThan(anchor, 0)
        wc.add(Tab(url: try file("short.txt", "short")), activate: true)
        XCTAssertEqual(wc.editorView.anchor, 0)
        wc.activate(0)
        XCTAssertEqual(wc.editorView.anchor, anchor)
    }

    func testUntouchedUntitledTabIsReplaced() throws {
        wc.add(Tab(document: Document()), activate: true)
        wc.add(Tab(url: try file("x.txt", "x")), activate: true)
        XCTAssertEqual(wc.tabs.map(\.title), ["x.txt"])
    }

    func testFindSelectsMatchesAndCounts() throws {
        wc.add(Tab(url: try file("find.txt", "alpha beta Alpha gamma alpha")), activate: true)
        wc.showFindBar(nil)
        wc.findBar.caseButton.state = .on
        wc.findBar.field.stringValue = "alpha"
        wc.findBar.onChange?()
        let doc = try XCTUnwrap(wc.activeDocument)
        func wait(_ cond: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait { doc.buffer.selection.range == 0..<5 && wc.findBar.countLabel.stringValue == "2 matches" }
        XCTAssertEqual(doc.buffer.selection.range, 0..<5)
        XCTAssertEqual(wc.findBar.countLabel.stringValue, "2 matches")
        wc.findNext(nil)
        wait { doc.buffer.selection.range == 23..<28 }
        XCTAssertEqual(doc.buffer.selection.range, 23..<28)
        wc.findBar.caseButton.state = .off
        wc.findNext(nil)                     // wraps
        wait { doc.buffer.selection.range == 0..<5 }
        XCTAssertEqual(doc.buffer.selection.range, 0..<5)
        wc.closeFindBar(nil)
        XCTAssertNil(wc.editorView.findHighlight)
    }
}

@MainActor
final class EditingCommandTests: XCTestCase {
    func makeView(_ text: String) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(0)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        return view
    }

    func text(_ v: EditorView) -> String { String(decoding: v.tree.copyBytes(0..<v.tree.byteCount), as: UTF8.self) }

    func testClipboardRoundTrip() throws {
        let v = try makeView("hello world")
        v.buffer.selection = Selection(anchor: 0, head: 5)
        v.cut(nil)
        XCTAssertEqual(text(v), " world")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "hello")
        v.buffer.setCaret(6)
        v.paste(nil)
        XCTAssertEqual(text(v), " worldhello")
        v.undo(nil)
        XCTAssertEqual(text(v), " world")
        v.undo(nil)
        XCTAssertEqual(text(v), "hello world")
        v.redo(nil)
        XCTAssertEqual(text(v), " world")
    }

    func testWordAndLineCommands() throws {
        let v = try makeView("foo bar baz\nnext")
        v.doCommand(by: #selector(NSResponder.moveWordRight(_:)))
        XCTAssertEqual(v.buffer.selection.head, 3)
        v.doCommand(by: #selector(NSResponder.moveWordRightAndModifySelection(_:)))
        XCTAssertEqual(v.buffer.selection.range, 3..<7)
        v.doCommand(by: #selector(NSResponder.moveWordRight(_:)))
        XCTAssertEqual(v.buffer.selection.head, 11)
        v.doCommand(by: #selector(NSResponder.deleteWordBackward(_:)))
        XCTAssertEqual(text(v), "foo bar \nnext")
        v.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
        XCTAssertEqual(text(v), "\nnext")
        v.doCommand(by: #selector(NSResponder.moveToEndOfDocument(_:)))
        v.doCommand(by: #selector(NSResponder.selectLine(_:)))
        XCTAssertEqual(v.buffer.selection.range, 1..<5)
    }

    func testUndoMenuTitleAndValidation() throws {
        let v = try makeView("")
        v.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        let item = NSMenuItem(title: "Undo", action: #selector(EditorView.undo(_:)), keyEquivalent: "z")
        XCTAssertTrue(v.validateMenuItem(item))
        XCTAssertEqual(item.title, "Undo Typing")
        let redo = NSMenuItem(title: "Redo", action: #selector(EditorView.redo(_:)), keyEquivalent: "Z")
        XCTAssertFalse(v.validateMenuItem(redo))
    }

    func testPasteTakesDocumentLineEndings() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("crlf-\(UUID().uuidString).txt")
        try Data("a\r\nb\r\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let crlf = try Document(url: url)
        let v = try XCTUnwrap(EditorView(document: crlf))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("x\ny\n", forType: .string)
        crlf.buffer.setCaret(0)
        v.paste(nil)
        XCTAssertEqual(text(v), "x\r\ny\r\na\r\nb\r\n")
        crlf.close()
    }
}
