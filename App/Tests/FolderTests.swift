import AppKit
import EditorCore
import SessionCore
import XCTest
@testable import CleanerEdit

/// Phase 5 folders through the app's own window: sidebar, FSEvents updates, quick-open, find and replace in files
/// (with unsaved edits), file operations, folder in the session.
@MainActor
final class FolderTests: XCTestCase {
    var dir: URL!
    var folderURL: URL { dir.appendingPathComponent("proj") }
    var windows: [MainWindowController] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("folder-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try write("README.md", "# Project\nneedle in the readme\n")
        try write("src/main.swift", "let a = 1\nprint(\"needle\")\n")
        try write("src/util/helpers.swift", "func helper() {}\n")
        try write("build/out.txt", "needle in build output\n")
        try write(".gitignore", "build/\n")
        try write(".git/HEAD", "ref: refs/heads/main\n")
    }

    override func tearDown() async throws {
        for wc in windows {
            for t in wc.tabs { t.close() }
            wc.closeFolder(nil)
            wc.window?.orderOut(nil)
        }
        windows.removeAll()
        ContainerFiles.sink = nil               // set by the session test's SessionController
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    func write(_ rel: String, _ text: String) throws -> URL {
        let url = folderURL.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    func text(_ d: Document?) -> String? { d.map { String(decoding: $0.tree.copyBytes(0..<$0.tree.byteCount), as: UTF8.self) } }

    /// Spins the main run loop until `condition` holds; returns the seconds it took, or nil on timeout.
    @discardableResult
    func wait(_ timeout: TimeInterval = 20, _ condition: () -> Bool) -> TimeInterval? {
        let start = Date()
        while !condition() {
            if Date().timeIntervalSince(start) > timeout { return nil }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return Date().timeIntervalSince(start)
    }

    func makeWindow() throws -> MainWindowController {
        let wc = try XCTUnwrap(MainWindowController.make())
        windows.append(wc)
        return wc
    }

    func openFolder() throws -> MainWindowController {
        let wc = try makeWindow()
        wc.openFolder(folderURL)
        XCTAssertNotNil(wait { wc.folder?.index.isBuilt == true && wc.sidebar.root?.children != nil })
        return wc
    }

    func sidebarNames(_ wc: MainWindowController, _ path: String = "") -> [String]? {
        wc.sidebar.node(at: path)?.children?.map(\.name)
    }

    func testOpenFolderShowsSidebarAndIndex() throws {
        let wc = try openFolder()
        XCTAssertTrue(wc.isSidebarVisible)
        // Gitignored files are shown in the tree but not indexed; hidden directories are neither.
        XCTAssertEqual(sidebarNames(wc), ["build", "src", ".gitignore", "README.md"])
        XCTAssertEqual(wc.folder?.index.snapshot.paths, [".gitignore", "README.md", "src/main.swift", "src/util/helpers.swift"])
        // Lazy: a directory is listed when expanded.
        let src = try XCTUnwrap(wc.sidebar.node(at: "src"))
        XCTAssertNil(src.children)
        wc.sidebar.outline.expandItem(src)
        XCTAssertNotNil(wait { src.children != nil })
        XCTAssertEqual(sidebarNames(wc, "src"), ["util", "main.swift"])
        XCTAssertEqual(wc.window?.title, "proj")
    }

    /// PLAN 8 Phase 5: external create, rename and delete show in the tree (and the index) within 1 s.
    func testExternalChangesShowWithinOneSecond() throws {
        let wc = try openFolder()
        let src = try XCTUnwrap(wc.sidebar.node(at: "src"))
        wc.sidebar.outline.expandItem(src)
        XCTAssertNotNil(wait { src.children != nil })

        try write("src/new.swift", "x")
        let created = wait(2) { sidebarNames(wc, "src")?.contains("new.swift") == true
            && wc.folder?.index.snapshot.contains(Array("src/new.swift".utf8)) == true }
        XCTAssertNotNil(created)
        XCTAssertLessThan(created ?? 9, 1)

        try FileManager.default.moveItem(at: folderURL.appendingPathComponent("src/new.swift"),
                                         to: folderURL.appendingPathComponent("src/renamed.swift"))
        let renamed = wait(2) { (sidebarNames(wc, "src") ?? []).contains("renamed.swift") && !(sidebarNames(wc, "src") ?? []).contains("new.swift")
            && wc.folder?.index.snapshot.contains(Array("src/renamed.swift".utf8)) == true }
        XCTAssertLessThan(renamed ?? 9, 1)

        try FileManager.default.removeItem(at: folderURL.appendingPathComponent("src/renamed.swift"))
        let deleted = wait(2) { sidebarNames(wc, "src") == ["util", "main.swift"]
            && wc.folder?.index.snapshot.contains(Array("src/renamed.swift".utf8)) == false }
        XCTAssertLessThan(deleted ?? 9, 1)

        // A directory moved in from outside the folder is indexed with its contents.
        let outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("deep"), withIntermediateDirectories: true)
        try Data("y".utf8).write(to: outside.appendingPathComponent("deep/file.md"))
        try FileManager.default.moveItem(at: outside, to: folderURL.appendingPathComponent("moved"))
        let movedIn = wait(2) { wc.folder?.index.snapshot.contains(Array("moved/deep/file.md".utf8)) == true
            && sidebarNames(wc)?.contains("moved") == true }
        XCTAssertLessThan(movedIn ?? 9, 1)
    }

    func testQuickOpenListsFolderFiles() throws {
        let wc = try openFolder()
        wc.goToFile(nil)
        XCTAssertTrue(wc.isPaletteVisible)
        let palette = try XCTUnwrap(wc.window?.contentView?.subviews.compactMap { $0 as? CommandPalette }.first)
        XCTAssertEqual(palette.mode, .files)
        palette.field.stringValue = "help"
        palette.update()
        XCTAssertEqual(palette.items.first?.title, "helpers.swift")
        XCTAssertEqual(palette.items.first?.detail, "src/util")
        XCTAssertEqual(palette.items.first?.matched, [0, 1, 2, 3])
        // ">" switches to commands.
        palette.field.stringValue = ">find in files"
        palette.update()
        XCTAssertTrue(palette.items.contains { $0.title.contains("Find in Files") })
        palette.field.stringValue = "mainswift"
        palette.update()
        palette.runSelected()
        XCTAssertFalse(wc.isPaletteVisible)
        XCTAssertEqual(wc.activeDocument?.url?.lastPathComponent, "main.swift")
        // An open file is listed as a tab, first.
        wc.goToFile(nil)
        palette.field.stringValue = "main"
        palette.update()
        if case .tab = palette.items.first?.action {} else { XCTFail("open file not listed as a tab first") }
        wc.closePalette()
    }

    /// PLAN 8 Phase 5: find in files includes unsaved edits (open buffers are searched instead of the files).
    func testFindInFilesIncludesUnsavedEdits() throws {
        let wc = try openFolder()
        wc.open([folderURL.appendingPathComponent("src/util/helpers.swift")])
        let doc = try XCTUnwrap(wc.activeDocument)
        doc.buffer.setCaret(doc.tree.byteCount)
        wc.editorView.insertText("// needle added, not saved\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(doc.isDirty)

        wc.showFindInFiles(nil)
        let view = try XCTUnwrap(wc.findResultsTab?.findResults)
        XCTAssertTrue(wc.activeTab === wc.findResultsTab)
        var summary: FindInFiles.Summary?
        view.onFinish = { s, _ in summary = s }
        view.findField.stringValue = "needle"
        wc.runFindInFiles(view)
        XCTAssertNotNil(wait { summary != nil })
        let files = view.results.indices.map(view.relativePath(ofResult:))
        XCTAssertEqual(files, ["README.md", "src/main.swift", "src/util/helpers.swift"])     // build/ is gitignored
        XCTAssertEqual(view.results[2].fromBuffer, true)
        XCTAssertEqual(view.results[2].lines, [1])
        XCTAssertEqual(summary?.matches, 3)
        XCTAssertEqual(view.table.numberOfRows, 6)

        // A result opens its file with the match selected.
        view.openRow(3)
        XCTAssertEqual(wc.activeDocument?.url?.lastPathComponent, "main.swift")
        let sel = try XCTUnwrap(wc.activeDocument?.buffer.selection.range)
        XCTAssertEqual(wc.activeDocument?.tree.copyBytes(sel), Array("needle".utf8))
        // The results tab is not part of the session and has no document.
        XCTAssertNil(wc.findResultsTab?.document)
    }

    /// Replace in files goes through open buffers: dirty tabs, one undo step each, nothing written to disk.
    func testReplaceInFilesOpensDirtyTabs() throws {
        let wc = try openFolder()
        wc.showFindInFiles(nil)
        let view = try XCTUnwrap(wc.findResultsTab?.findResults)
        var finished = false
        view.onFinish = { _, _ in finished = true }
        view.findField.stringValue = "needle"
        view.replaceField.stringValue = "thread"
        wc.runFindInFiles(view)
        XCTAssertNotNil(wait { finished })
        var done: (Int, [String])?
        wc.replaceWithoutAsking = true
        wc.onReplaceInFilesDone = { n, failed in done = (n, failed) }
        wc.replaceInFiles(view)
        XCTAssertNotNil(wait { done != nil })
        XCTAssertEqual(done?.0, 2)
        XCTAssertEqual(done?.1, [])
        let main = try XCTUnwrap(wc.openBuffer("src/main.swift"))
        XCTAssertTrue(main.isDirty)
        XCTAssertEqual(text(main), "let a = 1\nprint(\"thread\")\n")
        XCTAssertEqual(try String(contentsOf: folderURL.appendingPathComponent("src/main.swift"), encoding: .utf8),
                       "let a = 1\nprint(\"needle\")\n")
        main.buffer.undo()
        XCTAssertEqual(text(main), "let a = 1\nprint(\"needle\")\n")
        XCTAssertTrue(wc.activeTab === wc.findResultsTab)      // tabs opened in the background
    }

    func testRenameAndTrashFollowOpenDocuments() throws {
        let wc = try openFolder()
        wc.open([folderURL.appendingPathComponent("README.md")])
        let doc = try XCTUnwrap(wc.activeDocument)
        var renameError: Error?? = .none
        wc.move("README.md", toName: "INTRO.md") { renameError = .some($0) }
        XCTAssertNotNil(wait { renameError != nil })
        XCTAssertNil(renameError!)
        XCTAssertNotNil(wait { doc.url?.lastPathComponent == "INTRO.md" })
        XCTAssertNotNil(wait(2) { self.sidebarNames(wc)?.contains("INTRO.md") == true })

        var trashError: Error?? = .none
        wc.trash(["INTRO.md"]) { trashError = .some($0) }
        XCTAssertNotNil(wait { trashError != nil })
        if let e = trashError! {
            // The container's temporary directory may have no Trash; the open document must be untouched then.
            XCTAssertFalse(doc.isMissingOnDisk, "\(e)")
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("INTRO.md").path))
            XCTAssertNotNil(wait(2) { self.sidebarNames(wc)?.contains("INTRO.md") == false })
        }

        wc.createFile(named: "fresh.txt", in: "src")
        XCTAssertNotNil(wait { wc.activeDocument?.url?.lastPathComponent == "fresh.txt" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("src/fresh.txt").path))
    }

    /// The window stays open with its folder when the last tab closes; closing the folder hides the sidebar.
    func testLastTabClosedKeepsFolderWindow() throws {
        let wc = try openFolder()
        wc.open([folderURL.appendingPathComponent("README.md")])
        XCTAssertTrue(wc.closeTab(at: 0))
        XCTAssertTrue(wc.tabs.isEmpty)
        XCTAssertNotNil(wc.folder)
        XCTAssertEqual(wc.window?.title, "proj")
        wc.toggleSidebar(nil)
        XCTAssertFalse(wc.isSidebarVisible)
        wc.toggleSidebar(nil)
        wc.closeFolder(nil)
        XCTAssertNil(wc.folder)
        XCTAssertFalse(wc.isSidebarVisible)
    }

    /// Folder and its tabs return from the session (the kill -9 harness, scripts/hotexit-harness.sh --folder, does
    /// this in the sandboxed Release build).
    func testFolderSessionRoundTrip() throws {
        let store = try SessionStore(directory: dir.appendingPathComponent("session"))
        let session = SessionController(store: store)
        let wc = try openFolder()
        wc.session = session
        attach(session, [wc])
        XCTAssertNotNil(wait { wc.folder?.bookmark != nil })
        wc.open([folderURL.appendingPathComponent("src/main.swift")])
        wc.activeDocument?.buffer.setCaret(0)
        wc.editorView.insertText("// dirty\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        wc.sidebarWidth = 300
        wc.showFindInFiles(nil)                 // not stored
        XCTAssertTrue(session.flush(wait: true))

        let loaded = try XCTUnwrap(store.load())
        let m = loaded.manifest
        XCTAssertEqual(m.tabs.count, 1)
        XCTAssertEqual(m.windows.count, 1)
        let w = m.windows[0]
        XCTAssertEqual(w.activeTab, 0)
        XCTAssertEqual(w.folderPath, folderURL.path)
        XCTAssertEqual(w.sidebarWidth, 300)
        XCTAssertEqual(w.sidebarHidden, false)
        for t in wc.tabs { t.close() }
        wc.closeFolder(nil)

        let (url, bookmark) = try XCTUnwrap(AppDelegate.resolveFolder(try XCTUnwrap(w.folderBookmark)))
        let wc2 = try makeWindow()
        wc2.openFolder(url, bookmark: bookmark)
        for r in m.tabs { wc2.add(Tab(record: r, store: store), activate: false) }
        wc2.activate(w.activeTab ?? 0)
        XCTAssertNotNil(wait { wc2.folder?.index.isBuilt == true })
        XCTAssertEqual(FolderController.realPath(wc2.folder!.url), FolderController.realPath(folderURL))
        XCTAssertEqual(text(wc2.activeDocument), "// dirty\nlet a = 1\nprint(\"needle\")\n")
        XCTAssertTrue(wc2.activeDocument?.isDirty ?? false)
    }
}
