import AppKit
import EditorCore
import SessionCore
import XCTest
@testable import CleanerEdit

/// Phase 8 (PLAN 3.13): several windows, one buffer per file, moving tabs between windows, per-window folders,
/// every window in the session, shared rendering state. The kill -9 harness (scripts/hotexit-harness.sh --windows 3)
/// covers the session path in the sandboxed Release build.
@MainActor
final class WindowsTests: XCTestCase {
    var dir: URL!
    var managers: [WindowManager] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("windows-tests-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        for name in ["a", "b", "c"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        for m in managers { closeAll(m) }
        managers.removeAll()
        ContainerFiles.sink = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func closeAll(_ m: WindowManager) {
        for wc in m.controllers {
            for t in wc.tabs { t.close() }
            wc.closeFolder(nil)
            wc.window?.orderOut(nil)
        }
    }

    func manager(session: SessionController? = nil) -> WindowManager {
        let m = WindowManager()
        m.session = session
        session?.windows = m
        managers.append(m)
        return m
    }

    func window(_ m: WindowManager) throws -> MainWindowController {
        let wc = try XCTUnwrap(m.newWindow(show: false))
        wc.editorView.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        return wc
    }

    @discardableResult
    func file(_ rel: String, _ s: String) throws -> URL {
        let url = dir.appendingPathComponent(rel)
        try Data(s.utf8).write(to: url)
        return url
    }

    func text(_ d: Document?) -> String? { d.map { String(decoding: $0.tree.copyBytes(0..<$0.tree.byteCount), as: UTF8.self) } }

    func type(_ wc: MainWindowController, _ s: String) {
        wc.editorView.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @discardableResult
    func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        return condition()
    }

    // MARK: One buffer per file

    func testFileOpenInAnotherWindowIsFocusedNotDuplicated() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        let url = try file("a/one.txt", "one\n")
        let other = try file("a/two.txt", "two\n")
        w1.open([url, other])
        XCTAssertEqual(w1.tabs.count, 2)
        w1.activate(1)

        // Opening it from the second window (sidebar, quick-open, Open…) shows the first window's tab.
        let shown = w2.open([url])
        XCTAssertTrue(shown === w1)
        XCTAssertTrue(w2.tabs.isEmpty)
        XCTAssertEqual(w1.activeIndex, 0)
        XCTAssertTrue(m.current === w1)
        // The same through the app's routing, with and without a new window.
        m.open([url], inNewWindow: true)
        XCTAssertEqual(m.controllers.count, 2)
        XCTAssertEqual(m.documents.filter { $0.url?.lastPathComponent == "one.txt" }.count, 1)
    }

    func testFilesDroppedOnAWindowOpenThere() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        w2.open([try file("a/other.txt", "other\n")])
        XCTAssertTrue(m.current === w2)
        let urls = [try file("a/one.txt", "one\n"), try file("a/two.txt", "two\n")]
        let content = try XCTUnwrap(w1.window?.contentView)
        XCTAssertTrue(content.registeredDraggedTypes.contains(.fileURL))

        let drop = FakeDrop()
        defer { drop.draggingPasteboard.releaseGlobally() }
        drop.draggingPasteboard.writeObjects(["text" as NSString])
        XCTAssertEqual(content.draggingEntered(drop), [], "only files")
        drop.draggingPasteboard.clearContents()
        drop.draggingPasteboard.writeObjects(urls as [NSURL])
        XCTAssertEqual(content.draggingEntered(drop), .copy)
        XCTAssertTrue(content.performDragOperation(drop))
        XCTAssertTrue(wait { w1.tabs.count == 2 })
        XCTAssertEqual(w1.tabs.map(\.title), ["one.txt", "two.txt"])
        XCTAssertEqual(text(w1.activeDocument), "two\n")
        XCTAssertEqual(w2.tabs.count, 1, "the window dropped on, not the current one")
        XCTAssertTrue(m.current === w1)
    }

    // MARK: Moving tabs

    func testMovingADirtyTabKeepsContentUndoSelectionAndScroll() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        let long = (0..<300).map { "line \($0)" }.joined(separator: "\n")
        let url = try file("a/long.txt", long)
        w1.open([url])
        w1.add(Tab(document: Document()), activate: false, at: 0)
        w1.activate(1)
        let doc = try XCTUnwrap(w1.activeDocument)
        doc.buffer.setCaret(0)
        type(w1, "edited ")
        w1.editorView.scroll(by: CGSize(width: 0, height: w1.editorView.style.rowHeight * 40 + 2))
        doc.buffer.selection = Selection(anchor: 20, head: 25)
        let scroll = w1.editorView.viewState
        let tab = try XCTUnwrap(w1.activeTab)
        w2.add(Tab(document: Document(untitled: PieceTree(Array("other".utf8)))), activate: true)

        XCTAssertTrue(m.move(tab, to: w2, at: 0))
        XCTAssertEqual(w1.tabs.count, 1)
        XCTAssertEqual(w1.activeIndex, 0)
        XCTAssertEqual(w2.tabs.count, 2)
        XCTAssertTrue(w2.tabs[0] === tab)
        XCTAssertEqual(w2.activeIndex, 0)
        XCTAssertTrue(w2.activeDocument === doc)              // the same buffer, not a copy
        XCTAssertTrue(w2.editorView.document === doc)
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(text(doc), "edited " + long)
        XCTAssertEqual(doc.buffer.selection, Selection(anchor: 20, head: 25))
        XCTAssertEqual(w2.editorView.viewState.anchor, scroll.anchor)
        XCTAssertEqual(w2.editorView.viewState.yOffset, scroll.yOffset)
        XCTAssertTrue(m.current === w2)
        // Undo works in the new window and goes back to the file's text.
        w2.editorView.undo(nil)
        XCTAssertEqual(text(doc), long)
        XCTAssertFalse(doc.isDirty)
        w2.editorView.redo(nil)
        XCTAssertEqual(text(doc), "edited " + long)
        // Typing in the new window edits the moved buffer; the old window no longer shows it.
        type(w2, "more ")
        XCTAssertFalse(w1.editorView.document === doc)
        XCTAssertTrue(text(doc)!.contains("more "))
    }

    func testMovingTheLastTabClosesAWindowWithoutAFolder() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        w1.add(Tab(document: Document(untitled: PieceTree(Array("x".utf8)))), activate: true)
        w2.add(Tab(document: Document()), activate: true)
        m.move(try XCTUnwrap(w1.activeTab), to: w2)
        XCTAssertEqual(m.controllers.count, 1)
        XCTAssertTrue(m.controllers.first === w2)
        XCTAssertEqual(w2.tabs.count, 2)
        XCTAssertEqual(w2.activeIndex, 1)              // at the end when no index is given
    }

    func testMoveToNewWindowAndReorderWithinAWindow() throws {
        let m = manager()
        let w1 = try window(m)
        let tabs = (0..<3).map { k in Tab(document: Document(untitled: PieceTree(Array("t\(k)".utf8)))) }
        for t in tabs { w1.add(t, activate: true, at: w1.tabs.count) }
        // Dropped on its own bar: an insertion index, as the tab bar reports it.
        m.move(tabs[0], to: w1, at: 3)
        XCTAssertTrue(w1.tabs.map(\.id) == [tabs[1].id, tabs[2].id, tabs[0].id])
        m.move(tabs[0], to: w1, at: 0)
        XCTAssertTrue(w1.tabs.map(\.id) == tabs.map(\.id))
        m.move(tabs[0], to: w1, at: 2)             // between the second and third
        XCTAssertTrue(w1.tabs.map(\.id) == [tabs[1].id, tabs[0].id, tabs[2].id])
        m.move(tabs[0], to: w1, at: 0)

        w1.activate(1)
        w1.moveTabToNewWindow(nil)
        XCTAssertEqual(m.controllers.count, 2)
        let w2 = try XCTUnwrap(m.current)
        XCTAssertFalse(w2 === w1)
        XCTAssertTrue(w2.activeTab === tabs[1])
        XCTAssertEqual(w1.tabs.count, 2)
        XCTAssertTrue(m.moveToNewWindow(tabs[0], topLeft: NSPoint(x: 100, y: 700)) != nil)
        XCTAssertEqual(m.controllers.count, 3)
        // At x 100 unless the screen is too narrow for that (CI); y may be constrained to the screen.
        let frame = try XCTUnwrap(m.current?.window?.frame), visible = try XCTUnwrap(m.current?.window?.screen?.visibleFrame)
        XCTAssertEqual(frame.minX, min(100, visible.maxX - frame.width), accuracy: 1)
        // A results tab belongs to its window's folder and does not move.
        let results = Tab(findResults: FindInFilesView())
        w1.add(results, activate: false)
        XCTAssertFalse(m.move(results, to: w2))
        XCTAssertNil(m.moveToNewWindow(results))
    }

    // MARK: Folders per window

    func testFolderRoutingAndPerWindowFolders() throws {
        let m = manager()
        let w1 = try window(m)
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b"), c = dir.appendingPathComponent("c")
        m.open([a])
        XCTAssertEqual(m.controllers.count, 1)
        XCTAssertEqual(w1.folder.map { FolderController.realPath($0.url) }, a.path)

        // The current window has a folder: asked; "New Window" opens it in its own window.
        var asked = 0
        m.folderChoice = { _, _ in asked += 1; return .newWindow }
        m.open([b])
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(m.controllers.count, 2)
        let w2 = try XCTUnwrap(m.window(withFolder: b))
        XCTAssertTrue(m.current === w2)
        XCTAssertEqual(w1.folder.map { FolderController.realPath($0.url) }, a.path)

        // Already open in a window: that window comes forward, nothing is asked or created.
        m.open([a])
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(m.controllers.count, 2)
        XCTAssertTrue(m.current === w1)

        // "Replace" keeps the window and swaps its folder.
        m.folderChoice = { _, _ in .replace }
        m.open([c])
        XCTAssertEqual(m.controllers.count, 2)
        XCTAssertEqual(w1.folder.map { FolderController.realPath($0.url) }, c.path)

        // Open in New Window: never asks, and files go with the folder.
        m.folderChoice = { _, _ in XCTFail("asked"); return .cancel }
        let note = try file("a/note.txt", "n")
        m.open([a, note], inNewWindow: true)
        XCTAssertEqual(m.controllers.count, 3)
        let w3 = try XCTUnwrap(m.window(withFolder: a))
        XCTAssertEqual(w3.tabs.map(\.title), ["note.txt"])

        // Several folders at once (a Finder drop): one window each.
        let d = dir.appendingPathComponent("d"), e = dir.appendingPathComponent("e")
        for u in [d, e] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        m.open([d, e], inNewWindow: true)
        XCTAssertEqual(m.controllers.count, 5)
        XCTAssertNotNil(m.window(withFolder: d))
        XCTAssertNotNil(m.window(withFolder: e))
    }

    func testFindInFilesSearchesUnsavedTextOfEveryWindow() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        let a = dir.appendingPathComponent("a")
        let url = try file("a/src.txt", "on disk\n")
        w1.openFolder(a)
        w2.open([url])
        type(w2, "unsaved ")
        // The folder window sees the other window's buffer, and finds and replaces through it.
        XCTAssertEqual(w1.folderBuffers().keys.sorted(), ["src.txt"])
        XCTAssertTrue(w1.openBuffer("src.txt") === w2.activeDocument)
        XCTAssertTrue(try w1.loadedDocument(for: url) === w2.activeDocument)
        XCTAssertTrue(w1.tabs.isEmpty)
    }

    // MARK: Session

    func testSessionRestoresEveryWindowFolderAndTab() throws {
        let store = try SessionStore(directory: dir.appendingPathComponent("session"))
        let session = SessionController(store: store)
        let m = manager(session: session)
        var expected: [(folder: String, texts: [String], active: Int)] = []
        let frames = [NSRect(x: 100, y: 100, width: 700, height: 500), NSRect(x: 160, y: 140, width: 640, height: 480),
                      NSRect(x: 220, y: 180, width: 800, height: 520)]
        for (k, name) in ["a", "b", "c"].enumerated() {
            let wc = try window(m)
            wc.window?.setFrame(frames[k], display: false)
            let folder = dir.appendingPathComponent(name)
            wc.openFolder(folder)
            XCTAssertTrue(wait { wc.folder?.bookmark != nil })
            let url = try file("\(name)/f.txt", "file \(name)\n")
            wc.open([url])
            type(wc, "dirty \(name) ")
            wc.add(Tab(document: Document()), activate: true)
            type(wc, "untitled \(name)")
            wc.add(Tab(document: Document(untitled: PieceTree(Array("second \(name)".utf8)))), activate: false)
            wc.activate(k % 3)
            expected.append((folder.path, ["dirty \(name) file \(name)\n", "untitled \(name)", "second \(name)"], k % 3))
        }
        m.focus(try XCTUnwrap(m.window(withFolder: dir.appendingPathComponent("b"))))     // window "b" in front
        let order = m.controllers.map { $0.folder!.url.path }
        XCTAssertEqual(order.first, expected[1].folder)
        XCTAssertTrue(session.flush(wait: true))
        let manifest = try XCTUnwrap(SessionStore.decode(try Data(contentsOf: store.manifestURL)))
        XCTAssertEqual(manifest.windows.count, 3)
        XCTAssertEqual(manifest.windows.map(\.folderPath), order)

        // kill -9: nothing is closed; a new process restores.
        for wc in m.controllers { for t in wc.tabs { t.document?.stopPresentingForTests() } }
        let session2 = SessionController(store: try SessionStore(directory: dir.appendingPathComponent("session")))
        let m2 = manager(session: session2)
        let loaded = try XCTUnwrap(session2.load())
        for r in loaded.manifest.tabs {
            do { _ = try Tab(record: r, store: session2.store).load() } catch { print("DEBUG \(r.path ?? "untitled") \(error)") }
        }
        AppDelegate.restore(loaded.manifest.windows, into: m2, store: session2.store)
        XCTAssertEqual(m2.controllers.count, 3)
        XCTAssertEqual(m2.controllers.map { $0.folder!.url.path }, order)
        for e in expected {
            let wc = try XCTUnwrap(m2.window(withFolder: URL(fileURLWithPath: e.folder)))
            XCTAssertEqual(wc.activeIndex, e.active)
            XCTAssertEqual(wc.tabs.map(\.isLoaded), (0..<3).map { $0 == e.active })     // only the active tab loads
            let k = expected.firstIndex { $0.folder == e.folder }!
            XCTAssertEqual(wc.window?.frame, frames[k])
            for (i, t) in e.texts.enumerated() {
                wc.activate(i)
                XCTAssertEqual(text(wc.activeDocument), t)
                XCTAssertTrue(wc.activeDocument?.isDirty ?? false)
            }
        }
    }

    func testSnapshotsFollowATabMovedBeforeItsCommit() throws {
        let store = try SessionStore(directory: dir.appendingPathComponent("session"))
        let session = SessionController(store: store)
        let m = manager(session: session)
        let w1 = try window(m), w2 = try window(m)
        let tab = Tab(document: Document())
        w1.add(tab, activate: true)
        type(w1, "text")
        w2.add(Tab(document: Document(untitled: PieceTree(Array("y".utf8)))), activate: true)
        var committed = false
        session.flush()                     // written in the background…
        let gen = session.generation        // (earlier captures may still be committing: wait for this one)
        session.onCommit = { g, _, _, _, ok in if g == gen { committed = ok } }
        m.move(tab, to: w2)                 // …while the tab changes windows
        XCTAssertTrue(wait { committed })
        // The commit finds it in its new window (on a slow machine a later capture may supersede this one: wait).
        XCTAssertTrue(wait { tab.snapshot != nil && tab.pendingSnapshot == nil })
    }

    // MARK: Shared rendering state (PLAN 3.13 RAM)

    func testWindowsShareShapingAndReleaseDrawablesWhenHidden() throws {
        let m = manager()
        let w1 = try window(m), w2 = try window(m)
        XCTAssertTrue(w1.editorView.shaper === w2.editorView.shaper)
        let view = w1.editorView
        view.layoutSubtreeIfNeeded()
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        let size = layer.drawableSize
        view.isHiddenFromScreen = true
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1, height: 1))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1, height: 1))     // layout does not bring them back
        view.isHiddenFromScreen = false
        XCTAssertEqual(layer.drawableSize, size)
    }
}

/// A drag with its own pasteboard, for calling a drop target directly.
private final class FakeDrop: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .every }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
