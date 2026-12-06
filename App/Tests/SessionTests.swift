import AppKit
import EditorCore
import SessionCore
import XCTest
@testable import CleanerEdit

/// Phase 2 hot exit through the app's own window, tabs and documents: capture, restore, conflicts, debounce.
/// The kill -9 harness (scripts/hotexit-harness.sh) covers the same paths in the sandboxed Release build.
@MainActor
final class SessionTests: XCTestCase {
    var dir: URL!
    var windows: [MainWindowController] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("files"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for wc in windows {
            for t in wc.tabs { t.close() }
            wc.window?.orderOut(nil)
        }
        windows.removeAll()
        try? FileManager.default.removeItem(at: dir)
    }

    func file(_ name: String, _ s: String) throws -> URL {
        let url = dir.appendingPathComponent("files/\(name)")
        try Data(s.utf8).write(to: url)
        return url
    }

    func text(_ d: Document?) -> String? { d.map { String(decoding: $0.tree.copyBytes(0..<$0.tree.byteCount), as: UTF8.self) } }

    func makeSession() throws -> (SessionController, MainWindowController) {
        let session = SessionController(store: try SessionStore(directory: dir.appendingPathComponent("session")))
        let wc = try XCTUnwrap(MainWindowController.make())
        windows.append(wc)
        wc.session = session
        attach(session, [wc])
        return (session, wc)
    }

    /// Flushes and waits for the commit callback on the main queue.
    func flushAndWait(_ session: SessionController) -> Int {
        var written = -1
        let expected = session.generation + 1
        session.onCommit = { gen, _, _, n, ok in
            guard gen == expected else { return }
            XCTAssertTrue(ok)
            written = n
        }
        session.flush(wait: true)
        let deadline = Date().addingTimeInterval(5)
        while written < 0 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return written
    }

    /// A new launch: load the store and restore its tabs as AppDelegate does.
    func relaunch() throws -> (SessionController, MainWindowController, SessionStore.Loaded) {
        // The previous "process" ends: its documents stop presenting their files (two presenters of one file on
        // the main queue would deadlock a coordinated save).
        for wc in windows { for t in wc.tabs { t.close() } }
        let (session, wc) = try makeSession()
        let loaded = try XCTUnwrap(session.load())
        for r in loaded.manifest.tabs { wc.add(Tab(record: r, store: session.store), activate: false) }
        wc.activate(loaded.manifest.windows.first?.activeTab ?? 0)
        return (session, wc, loaded)
    }

    func testTabsTextSelectionsAndScrollRoundTrip() throws {
        let (session, wc) = try makeSession()
        let long = (0..<400).map { "line \($0)" }.joined(separator: "\n")
        let cleanURL = try file("clean.txt", long)
        let dirtyURL = try file("dirty.txt", "on disk\n")
        wc.add(Tab(url: cleanURL), activate: true)
        wc.editorView.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        wc.editorView.scroll(by: CGSize(width: 0, height: wc.editorView.style.rowHeight * 50 + 3))
        let cleanScroll = wc.editorView.viewState
        wc.activeDocument!.buffer.selection = Selection(anchor: 10, head: 14)

        wc.add(Tab(url: dirtyURL), activate: true)
        wc.activeDocument!.buffer.setCaret(7)
        wc.editorView.insertText(" + mine", replacementRange: NSRange(location: NSNotFound, length: 0))

        wc.add(Tab(document: Document()), activate: true)
        wc.editorView.insertText("untitled 日本 😀", replacementRange: NSRange(location: NSNotFound, length: 0))
        wc.add(Tab(document: Document()), activate: true)              // empty Untitled: no snapshot
        wc.add(Tab(url: try file("never-opened.txt", "lazy")), activate: false)
        wc.activate(1)

        XCTAssertEqual(flushAndWait(session), 2)                       // dirty file + non-empty untitled
        XCTAssertEqual(flushAndWait(session), 0)                       // unchanged: snapshots reused

        let (_, wc2, loaded) = try relaunch()
        XCTAssertFalse(loaded.fromBackup)
        XCTAssertEqual(wc2.tabs.map(\.title), ["clean.txt", "dirty.txt", "Untitled", "Untitled", "never-opened.txt"])
        XCTAssertEqual(wc2.activeIndex, 1)
        XCTAssertEqual(wc2.tabs.map(\.isLoaded), [false, true, false, false, false])
        let dirty = try XCTUnwrap(wc2.activeDocument)
        XCTAssertEqual(text(dirty), "on disk + mine\n")
        XCTAssertTrue(dirty.isDirty)
        XCTAssertFalse(dirty.hasExternalConflict)
        XCTAssertEqual(dirty.buffer.selection, Selection(caret: 14))
        // The restored dirty file saves in place, no panel.
        try dirty.save()
        XCTAssertEqual(try String(contentsOf: dirtyURL, encoding: .utf8), "on disk + mine\n")

        wc2.activate(0)
        XCTAssertEqual(text(wc2.activeDocument), long)
        XCTAssertFalse(wc2.activeDocument!.isDirty)
        XCTAssertEqual(wc2.activeDocument!.buffer.selection, Selection(anchor: 10, head: 14))
        XCTAssertEqual(wc2.editorView.viewState.anchor, cleanScroll.anchor)
        XCTAssertEqual(wc2.editorView.viewState.yOffset, cleanScroll.yOffset)
        wc2.activate(2)
        XCTAssertEqual(text(wc2.activeDocument), "untitled 日本 😀")
        XCTAssertNil(wc2.activeDocument!.url)
        XCTAssertTrue(wc2.activeDocument!.isDirty)
        wc2.activate(3)
        XCTAssertEqual(text(wc2.activeDocument), "")
        wc2.activate(4)
        XCTAssertEqual(text(wc2.activeDocument), "lazy")
    }

    func testDirtyBufferWhoseFileChangedIsAConflict() throws {
        let (session, wc) = try makeSession()
        let url = try file("c.txt", "base\n")
        wc.add(Tab(url: url), activate: true)
        wc.editorView.insertText("mine ", replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = flushAndWait(session)
        wc.activeTab!.close()
        try Data("theirs\n".utf8).write(to: url)

        let (_, wc2, _) = try relaunch()
        let doc = try XCTUnwrap(wc2.activeDocument)
        XCTAssertTrue(doc.hasExternalConflict)
        XCTAssertEqual(text(doc), "mine base\n")
        wc2.resolveConflict(doc, .openBoth)
        XCTAssertEqual(wc2.tabs.count, 2)
        XCTAssertEqual(text(doc), "theirs\n")
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(text(wc2.tabs[1].document), "mine base\n")
        XCTAssertNil(wc2.tabs[1].document?.url)
        XCTAssertTrue(wc2.tabs[1].isDirty)
    }

    func testDirtyBufferWhoseFileWasDeletedKeepsTextAndPath() throws {
        let (session, wc) = try makeSession()
        let url = try file("gone.txt", "text")
        wc.add(Tab(url: url), activate: true)
        wc.editorView.insertText("more ", replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = flushAndWait(session)
        wc.activeTab!.close()
        try FileManager.default.removeItem(at: url)

        let (_, wc2, _) = try relaunch()
        let doc = try XCTUnwrap(wc2.activeDocument)
        XCTAssertEqual(text(doc), "more text")
        XCTAssertTrue(doc.isMissingOnDisk)
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(doc.url?.lastPathComponent, "gone.txt")
    }

    func testCleanFileChangedOnDiskReloadsSilently() throws {
        let (session, wc) = try makeSession()
        let url = try file("clean.txt", "old")
        wc.add(Tab(url: url), activate: true)
        _ = flushAndWait(session)
        wc.activeTab!.close()
        try Data("new text".utf8).write(to: url)

        let (_, wc2, _) = try relaunch()
        XCTAssertEqual(text(wc2.activeDocument), "new text")
        XCTAssertFalse(wc2.activeDocument!.isDirty)
        XCTAssertFalse(wc2.activeDocument!.hasExternalConflict)
    }

    /// A Reopen with Encoding survives a restart while the file is unchanged.
    func testEncodingIsKept() throws {
        let (session, wc) = try makeSession()
        let url = dir.appendingPathComponent("files/latin.txt")
        try Data([0x43, 0x61, 0x66, 0xE9]).write(to: url)
        wc.add(Tab(url: url), activate: true)
        try wc.activeDocument!.reload(encoding: .isoLatin1)
        _ = flushAndWait(session)
        wc.activeTab!.close()
        let (_, wc2, _) = try relaunch()
        XCTAssertEqual(wc2.activeDocument?.encoding.encoding, .isoLatin1)
    }

    func testChangesAreDebouncedAndCapped() throws {
        let (session, wc) = try makeSession()
        wc.add(Tab(document: Document()), activate: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))       // the tab switch's capture
        var commits: [Date] = []
        session.onCommit = { _, _, _, _, _ in commits.append(Date()) }
        session.debounce = 0.5
        session.maxDelay = 1.2
        let start = Date()
        // Continuous changes every 0.2 s: the debounce never expires, the cap forces a capture.
        while Date().timeIntervalSince(start) < 2 {
            wc.editorView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertFalse(commits.isEmpty)
        XCTAssertLessThan(commits[0].timeIntervalSince(start), 1.6)
        // Then quiet: one more capture about 0.5 s after the last change, and nothing after it.
        let n = commits.count
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(commits.count, n + 1)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(commits.count, n + 1)
    }
}
