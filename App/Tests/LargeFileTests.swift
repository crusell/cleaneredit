import AppKit
import EditorCore
import SessionCore
import XCTest
@testable import CleanerEdit

/// Phase 3 through the app's documents, window and session: large-tier journal, background transcode and save,
/// post-save rebase, retired container files, uncloned fallback under external truncation.
@MainActor
final class LargeFileTests: XCTestCase {
    var dir: URL!
    var windows: [MainWindowController] = []
    var sessions: [SessionController] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("large-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("files"), withIntermediateDirectories: true)
        // Clones and add buffers go where the session's journal can reference them (as in the app).
        Document.buffersOverride = dir.appendingPathComponent("session/buffers")
    }

    override func tearDown() async throws {
        for wc in windows {
            for t in wc.tabs { t.close() }
            wc.window?.orderOut(nil)
        }
        windows.removeAll()
        sessions.removeAll()
        ContainerFiles.sink = nil
        Document.buffersOverride = nil
        Document.cloningDisabled = false
        try? FileManager.default.removeItem(at: dir)
    }

    /// About 9 MB of numbered lines: over the large-file threshold.
    static let size = ByteSource.smallFileLimit + 777_777
    static func lines(_ size: Int = size) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(size + 64)
        var i = 0
        while out.count < size {
            out += Array("line \(i) of a large file, with ü\n".utf8)
            i += 1
        }
        return Array(out[0..<size])
    }

    func file(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let url = dir.appendingPathComponent("files/\(name)")
        try Data(bytes).write(to: url)
        return url
    }

    func bytes(_ d: Document?) -> [UInt8] { d.map { $0.tree.copyBytes(0..<$0.tree.byteCount) } ?? [] }
    func size(_ path: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? -1 }

    func wait(_ what: String, timeout: TimeInterval = 20, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    func makeSession() throws -> (SessionController, MainWindowController) {
        let session = SessionController(store: try SessionStore(directory: dir.appendingPathComponent("session")))
        let wc = try XCTUnwrap(MainWindowController.make())
        windows.append(wc)
        sessions.append(session)
        wc.session = session
        attach(session, [wc])
        wc.editorView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        return (session, wc)
    }

    /// Flushes and waits for the commit; returns the manifest on disk.
    func flush(_ session: SessionController) throws -> SessionManifest {
        var done = false
        let expected = session.generation + 1
        session.onCommit = { gen, _, _, _, ok in
            if gen == expected { XCTAssertTrue(ok); done = true }
        }
        session.flush(wait: true)
        wait("commit") { done }
        return try XCTUnwrap(SessionStore.decode(try Data(contentsOf: session.store.manifestURL)))
    }

    /// The process ends without closing anything (kill -9), and a new one restores the session.
    func relaunch() throws -> (SessionController, MainWindowController) {
        for wc in windows { for t in wc.tabs { t.document?.stopPresentingForTests() } }
        let (session, wc) = try makeSession()
        let loaded = try XCTUnwrap(session.load())
        for r in loaded.manifest.tabs { wc.add(Tab(record: r, store: session.store), activate: false) }
        wc.activate(loaded.manifest.windows.first?.activeTab ?? 0)
        return (session, wc)
    }

    func type(_ wc: MainWindowController, _ s: String) {
        wc.editorView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    // MARK: Large tier (PLAN 5)

    func testDirtyLargeFileIsJournaledNotRewritten() throws {
        let (session, wc) = try makeSession()
        let url = try file("big.log", Self.lines())
        wc.add(Tab(url: url), activate: true)
        let doc = try XCTUnwrap(wc.activeDocument)
        XCTAssertNotNil(doc.clonePath)
        XCTAssertNotNil(doc.tree.add.path)                     // file-backed add buffer in the container
        doc.buffer.setCaret(Self.size / 2)
        type(wc, "edited in the middle\n")

        let m1 = try flush(session)
        let j1 = try XCTUnwrap(m1.tabs[0].journal)
        XCTAssertNil(m1.tabs[0].snapshot)
        XCTAssertEqual(j1.original, URL(fileURLWithPath: doc.clonePath!).lastPathComponent)
        XCTAssertEqual(j1.length, doc.tree.byteCount)
        XCTAssertLessThan(size(session.store.snapshotPath(j1.pieces)), 200)   // a piece list, not the text
        XCTAssertEqual(j1.addLength, 21)

        doc.buffer.setCaret(10)
        type(wc, "more")
        let j2 = try XCTUnwrap(try flush(session).tabs[0].journal)
        XCTAssertEqual(j2.add, j1.add)
        XCTAssertEqual(j2.addLength, 25)
        XCTAssertNotEqual(j2.pieces, j1.pieces)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.store.snapshotPath("\(m1.tabs[0].id).1.txt")))
        let expected = bytes(doc)

        let (session2, wc2) = try relaunch()
        let restored = try XCTUnwrap(wc2.activeDocument)
        XCTAssertTrue(restored.restoredFromJournal)
        XCTAssertTrue(restored.isDirty)
        XCTAssertFalse(restored.hasExternalConflict)
        XCTAssertEqual(bytes(restored), expected)
        wait("line index") { restored.tree.newlinesKnown }
        // Typing continues in the restored (now file-backed) add buffer; the next capture only syncs it.
        restored.buffer.setCaret(0)
        type(wc2, "X")
        let j3 = try XCTUnwrap(try flush(session2).tabs[0].journal)
        XCTAssertEqual(j3.add, j2.add)
        XCTAssertEqual(j3.addLength, 26)
        // The restored dirty file saves in place.
        try restored.save()
        XCTAssertEqual(Array(try Data(contentsOf: url)), bytes(restored))
        XCTAssertFalse(restored.isDirty)
    }

    func testLargeUntitledPasteWritesOnlyNewBytes() throws {
        let (session, wc) = try makeSession()
        wc.add(Tab(document: Document()), activate: true)
        let doc = try XCTUnwrap(wc.activeDocument)
        doc.buffer.replace(with: Self.lines(), kind: .other, name: "Paste")
        let j1 = try XCTUnwrap(try flush(session).tabs[0].journal)
        XCTAssertNil(j1.original)
        XCTAssertEqual(size(session.store.snapshotPath(j1.add)), Self.size)
        type(wc, "tail")
        let j2 = try XCTUnwrap(try flush(session).tabs[0].journal)
        XCTAssertEqual(j2.add, j1.add)
        XCTAssertEqual(size(session.store.snapshotPath(j2.add)), Self.size + 4)
        let expected = bytes(doc)

        let (_, wc2) = try relaunch()
        let restored = try XCTUnwrap(wc2.activeDocument)
        XCTAssertNil(restored.url)
        XCTAssertTrue(restored.isDirty && restored.restoredFromJournal)
        XCTAssertEqual(bytes(restored), expected)
        XCTAssertTrue(restored.tree.newlinesKnown)
    }

    func testSmallFileGrownLargeWritesItsOriginalOnce() throws {
        let (session, wc) = try makeSession()
        let url = try file("small.txt", Array("small file\n".utf8))
        wc.add(Tab(url: url), activate: true)
        let doc = try XCTUnwrap(wc.activeDocument)
        doc.buffer.setCaret(6)
        doc.buffer.replace(with: Self.lines(), kind: .other, name: "Paste")
        let j1 = try XCTUnwrap(try flush(session).tabs[0].journal)
        let original = try XCTUnwrap(j1.original)
        XCTAssertEqual(j1.originalLength, 11)
        type(wc, "!")
        let j2 = try XCTUnwrap(try flush(session).tabs[0].journal)
        XCTAssertEqual(j2.original, original)                 // not written again
        let expected = bytes(doc)
        let (_, wc2) = try relaunch()
        XCTAssertEqual(bytes(wc2.activeDocument), expected)
    }

    func testClosedTabRetiresItsCloneAfterTheNextCommit() throws {
        let (session, wc) = try makeSession()
        wc.add(Tab(url: try file("a.log", Self.lines())), activate: true)
        wc.add(Tab(document: Document()), activate: true)
        let doc = try XCTUnwrap(wc.tabs[0].document)
        let clone = try XCTUnwrap(doc.clonePath), add = try XCTUnwrap(doc.tree.add.path)
        XCTAssertTrue(wc.closeTab(at: 0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: clone))     // the last manifest may still need it
        _ = try flush(session)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clone))
        XCTAssertFalse(FileManager.default.fileExists(atPath: add))
    }

    // MARK: Uncloned fallback and truncation (PLAN 3.2)

    func testTruncatingTheOriginalOfAnUnclonedDocumentFromAnotherProcess() throws {
        Document.cloningDisabled = true
        let data = Self.lines()
        let url = try file("in-place.log", data)
        let doc = try Document(url: url)
        defer { doc.close() }
        XCTAssertTrue(doc.isUncloned && doc.isLarge)
        XCTAssertNil(doc.clonePath)
        wait("line index") { doc.tree.newlinesKnown }
        doc.buffer.setCaret(0)
        doc.buffer.insert("mine ")
        // Another process truncates the file in place.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", ": > \"$0\"", url.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertEqual(size(url.path), 0)
        // The whole buffer is still readable. On APFS the private mapping keeps the old bytes, so nothing is lost;
        // on volumes where pages vanish the map guard reads zeros and the document refuses to save (EditorCore
        // tests and scripts/truncate-test.sh cover that).
        let all = bytes(doc)
        XCTAssertEqual(all, Array("mine ".utf8) + data)
        wait("external change") { doc.hasExternalConflict }
        XCTAssertFalse(doc.isSourceDamaged)
        doc.keepBufferAfterConflict()
        try doc.save()
        XCTAssertEqual(Array(try Data(contentsOf: url)), all)
    }

    func testUnclonedLargeFileIsCopiedIntoTheJournalOnce() throws {
        Document.cloningDisabled = true
        let (session, wc) = try makeSession()
        let data = Self.lines()
        let url = try file("other-volume.log", data)
        wc.add(Tab(url: url), activate: true)
        let doc = try XCTUnwrap(wc.activeDocument)
        XCTAssertTrue(doc.isUncloned)
        type(wc, "edit")
        let j1 = try XCTUnwrap(try flush(session).tabs[0].journal)
        let copy = try XCTUnwrap(j1.original)
        XCTAssertEqual(Array(try Data(contentsOf: session.store.buffers.appendingPathComponent(copy))), data)
        type(wc, "ed")
        let j2 = try XCTUnwrap(try flush(session).tabs[0].journal)
        XCTAssertEqual(j2.original, copy)                     // written once
        // The original changes on disk after the copy: the restored buffer still has the text it had.
        try Data("replaced".utf8).write(to: url)
        let expected = bytes(doc)
        let (_, wc2) = try relaunch()
        let restored = try XCTUnwrap(wc2.activeDocument)
        XCTAssertEqual(bytes(restored), expected)
        XCTAssertTrue(restored.hasExternalConflict)
    }

    // MARK: Background save and rebase (PLAN 3.2)

    func testBackgroundSaveRebasesOnACloneOfTheSavedFile() throws {
        let url = try file("save.log", Self.lines())
        let doc = try Document(url: url)
        defer { doc.close() }
        wait("line index") { doc.tree.newlinesKnown }
        let oldClone = try XCTUnwrap(doc.clonePath)
        doc.buffer.setCaret(100)
        doc.buffer.insert("typed\n")
        let edited = bytes(doc)
        XCTAssertGreaterThan(doc.tree.pieceCount, 100)
        var saved = false
        var failure: Error?
        doc.saveInBackground { error in failure = error; saved = true }
        XCTAssertTrue(doc.isSaving)
        wait("save") { saved }
        XCTAssertNil(failure)
        XCTAssertFalse(doc.isSaving || doc.isDirty)
        XCTAssertEqual(Array(try Data(contentsOf: url)), edited)
        // One run over a fresh clone, line counts carried over, the old clone deleted (no session here).
        XCTAssertNotEqual(doc.clonePath, oldClone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldClone))
        XCTAssertEqual(doc.tree.spans(), [PieceSpan(source: .original, offset: 0, length: edited.count)])
        XCTAssertTrue(doc.tree.newlinesKnown)
        XCTAssertEqual(bytes(doc), edited)
        // Undo and redo still work across the rebase, and redo returns to the saved state.
        XCTAssertTrue(doc.undo())
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(bytes(doc), Self.lines())
        XCTAssertTrue(doc.redo())
        XCTAssertFalse(doc.isDirty)
    }

    func testEditsDuringABackgroundSaveStayDirty() throws {
        let url = try file("busy.log", Self.lines())
        let doc = try Document(url: url)
        defer { doc.close() }
        doc.buffer.insert("a")
        var saved = false
        doc.saveInBackground { _ in saved = true }
        let snapshot = bytes(doc)
        doc.buffer.insert("b")
        wait("save") { saved }
        XCTAssertEqual(Array(try Data(contentsOf: url)), snapshot)
        XCTAssertTrue(doc.isDirty)
    }

    // MARK: Background transcoding (PLAN 3.9)

    func testLargeUTF16FileTranscodesInTheBackground() throws {
        let unit = "UTF-16 line café 😀\r\n"
        let text = String(repeating: unit, count: ByteSource.smallFileLimit / (unit.utf16.count * 2) + 100)
        var data: [UInt8] = [0xFF, 0xFE]
        for u in text.utf16 { data += [UInt8(u & 0xFF), UInt8(u >> 8)] }
        let url = try file("wide.txt", data)
        let doc = try Document(url: url)
        defer { doc.close() }
        XCTAssertNotNil(doc.loadProgress)
        XCTAssertFalse(doc.isEditable)
        XCTAssertEqual(doc.tree.byteCount, 0)
        wait("transcode") { doc.loadProgress == nil }
        XCTAssertEqual(doc.encoding, EncodingInfo(.utf16LE, bom: true))
        XCTAssertEqual(bytes(doc), Array(text.utf8))
        XCTAssertTrue(doc.isEditable)
        XCTAssertFalse(doc.isDirty)
        XCTAssertNotNil(doc.transcodedPath)
        XCTAssertEqual(doc.lineEndings.majority, .crlf)
        // Saved back unchanged: byte-identical.
        try doc.save()
        XCTAssertEqual(Array(try Data(contentsOf: url)), data)
    }
}
