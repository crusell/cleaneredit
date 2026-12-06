import AppKit
import EditorCore

/// Folder support (PLAN 3.11): sidebar, file operations, quick-open, find and replace in files.
extension MainWindowController {
    // MARK: Opening files

    /// Opens `urls` as tabs. Only the last one is loaded now; the others load when first activated (PLAN 3.10).
    /// A file already open in another window is not opened twice (PLAN 3.13): if it is the last one, that window
    /// and tab are focused instead. Returns the window showing the last file.
    @discardableResult
    func open(_ urls: [URL]) -> MainWindowController {
        guard !urls.isEmpty else { return self }
        var last: Int?
        var elsewhere: (MainWindowController, Tab)?
        var insertAt: Int?          // keep the order of `urls`; each new tab goes after the previous one
        for url in urls {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            if let i = index(of: url) { last = i; elsewhere = nil; continue }
            if let (wc, tab) = manager?.locate(url) {
                elsewhere = (wc, tab)
                continue
            }
            elsewhere = nil
            add(Tab(url: url), activate: false, at: insertAt)
            last = index(of: url)
            insertAt = last.map { $0 + 1 }
        }
        if let (wc, tab) = elsewhere, let i = wc.tabs.firstIndex(where: { $0 === tab }) {
            if let last, last != activeIndex { activate(last) }
            wc.activate(i)
            manager?.focus(wc)
            return wc
        }
        if let last { activate(last) }
        if let manager { manager.focus(self) } else { window?.makeKeyAndOrderFront(nil) }
        return self
    }

    // MARK: Folder

    /// Opens `url` as this window's folder (replacing any other), shows the sidebar and starts indexing.
    func openFolder(_ url: URL, bookmark: Data? = nil) {
        closeFolder(nil)
        let f = FolderController(url: url, bookmark: bookmark)
        folder = f
        f.onIndexChange = { [weak self] in self?.folderIndexChanged() }
        f.onDirectoriesChange = { [weak self] dirs in self?.sidebar.refresh(dirs) }
        sidebar.show(f)
        setSidebarVisible(true)
        f.start()
        updatePreview()
        refresh()
    }

    @objc func closeFolder(_ sender: Any?) {
        guard let f = folder else { return }
        // Results and a waiting search hold paths relative to this folder: they must not run against the next one.
        pendingFindInFiles = nil
        if let t = findResultsTab, let i = tabs.firstIndex(where: { $0 === t }) { closeTab(at: i) }
        f.close()
        folder = nil
        updatePreview()
        sidebar.show(nil)
        setSidebarVisible(false)
        if tabs.isEmpty, sender != nil { window?.close() }
        refresh()
    }

    func setSidebarVisible(_ visible: Bool) {
        isSidebarVisible = visible
        sidebar.isHidden = !visible
        divider.isHidden = !visible
        window?.contentView?.needsLayout = true
        session?.noteChange()
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard folder != nil else { return NSSound.beep() }
        setSidebarVisible(!isSidebarVisible)
    }

    private func folderIndexChanged() {
        if isPaletteVisible { paletteIndexChanged() }
        if let run = pendingFindInFiles, folder?.index.isBuilt == true {
            pendingFindInFiles = nil
            run()
        }
        onFolderIndexChange?()
    }

    func setUpSidebarActions() {
        sidebar.onOpen = { [weak self] url in self?.open([url]) }
        sidebar.onNewFile = { [weak self] dir in self?.newFile(in: dir) }
        sidebar.onRename = { [weak self] path in self?.rename(path) }
        sidebar.onTrash = { [weak self] paths in self?.trash(paths) }
        sidebar.onReveal = { [weak self] paths in self?.reveal(paths) }
    }

    // MARK: File operations (off the main thread; coordinated, so open documents follow moves and deletions)

    @objc func newFileInFolder(_ sender: Any?) {
        guard folder != nil else { return NSSound.beep() }
        newFile(in: isSidebarVisible ? sidebar.targetDirectory : "")
    }

    func newFile(in dir: String) {
        guard let f = folder, let name = ask("New File", info: "In “\(dir.isEmpty ? f.name : dir)”", value: "untitled.txt") else { return }
        createFile(named: name, in: dir)
    }

    /// Creates an empty file `name` in folder directory `dir` and opens it.
    func createFile(named name: String, in dir: String) {
        guard let f = folder else { return }
        let url = f.absoluteURL(dir.isEmpty ? name : dir + "/" + name)
        f.perform { [weak self] in
            let ok = !FileManager.default.fileExists(atPath: url.path) && FileManager.default.createFile(atPath: url.path, contents: Data())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard ok else {
                        self.presentError(DocumentError(message: "Couldn’t create “\(name)”.", detail: "A file with that name may already exist."))
                        return
                    }
                    self.sidebar.refresh([dir])
                    self.open([url])
                }
            }
        }
    }

    func rename(_ path: String) {
        guard folder != nil, !path.isEmpty else { return }
        let oldName = (path as NSString).lastPathComponent
        guard let name = ask("Rename", info: "Rename “\(oldName)” to:", value: oldName), name != oldName else { return }
        move(path, toName: name)
    }

    /// Renames folder item `path` to `name` in its directory, coordinated so open documents follow it.
    func move(_ path: String, toName name: String, done: (@MainActor (Error?) -> Void)? = nil) {
        guard let f = folder else { return }
        let from = f.absoluteURL(path)
        let to = from.deletingLastPathComponent().appendingPathComponent(name)
        f.perform { [weak self] in
            var failure: Error?
            var coordinationError: NSError?
            let c = NSFileCoordinator()
            c.coordinate(writingItemAt: from, options: .forMoving, writingItemAt: to, options: .forReplacing,
                         error: &coordinationError) { a, b in
                c.item(at: a, willMoveTo: b)
                do {
                    try FileManager.default.moveItem(at: a, to: b)
                    c.item(at: a, didMoveTo: b)
                } catch { failure = error }
            }
            let error = failure ?? coordinationError
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let done { done(error) } else if let error { self?.presentError(error) }
                    self?.sidebar.refresh([(path as NSString).deletingLastPathComponent])
                }
            }
        }
    }

    func trash(_ paths: [String], done: (@MainActor (Error?) -> Void)? = nil) {
        guard let f = folder, !paths.isEmpty, !paths.contains("") else { return }
        let urls = paths.map(f.absoluteURL)
        f.perform { [weak self] in
            var errors: [Error] = []
            for u in urls {
                var coordinationError: NSError?
                NSFileCoordinator().coordinate(writingItemAt: u, options: .forDeleting, error: &coordinationError) { a in
                    do { try FileManager.default.trashItem(at: a, resultingItemURL: nil) } catch { errors.append(error) }
                }
                if let coordinationError { errors.append(coordinationError) }
            }
            let failure = errors.first
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let done { done(failure) } else if let failure { self?.presentError(failure) }
                    self?.sidebar.refresh(paths.map { ($0 as NSString).deletingLastPathComponent })
                }
            }
        }
    }

    @objc func revealInFinder(_ sender: Any?) {
        let paths = isSidebarVisible ? sidebar.selectedPaths : []
        if folder != nil, !paths.isEmpty {
            reveal(paths)
        } else if let url = activeDocument?.url {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func reveal(_ paths: [String]) {
        guard let f = folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths.map(f.absoluteURL))
    }

    /// A name prompt. Nil when cancelled, empty, or not a plain file name.
    private func ask(_ title: String, info: String, value: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let dot = (value as NSString).deletingPathExtension.count
        DispatchQueue.main.async { field.currentEditor()?.selectedRange = NSRange(location: 0, length: dot) }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { NSSound.beep(); return nil }
        return name
    }

    // MARK: Quick-open (PLAN 3.11)

    @objc func goToFile(_ sender: Any?) { openPalette("", mode: .files) }

    // MARK: Find in files (PLAN 3.11)

    /// The window's results tab (made on first use).
    var findResultsTab: Tab? { tabs.first { $0.findResults != nil } }

    @objc func showFindInFiles(_ sender: Any?) {
        guard folder != nil else { return NSSound.beep() }
        var seed: String?
        if let doc = activeDocument, !doc.buffer.selection.isEmpty, doc.buffer.selection.range.count < 1000 {
            let bytes = doc.tree.copyBytes(doc.buffer.selection.range)
            if !bytes.contains(10) { seed = String(decoding: bytes, as: UTF8.self) }
        }
        let tab: Tab
        if let t = findResultsTab { tab = t } else {
            let view = FindInFilesView()
            view.onFind = { [weak self, weak view] in if let view { self?.runFindInFiles(view) } }
            view.onReplaceAll = { [weak self, weak view] in if let view { self?.replaceInFiles(view) } }
            view.onOpenMatch = { [weak self] rel, range in self?.openMatch(rel, range) }
            view.bufferText = { [weak self] rel in self?.openBuffer(rel)?.tree }
            view.absolutePath = { [weak self] rel in self?.folder.map { $0.root + "/" + rel } ?? rel }
            tab = Tab(findResults: view)
            add(tab, activate: false, at: tabs.count)
        }
        if let seed, let view = tab.findResults {
            view.findField.stringValue = view.regexBox.state == .on ? Self.escapeRegex(seed) : seed
        }
        if let i = tabs.firstIndex(where: { $0 === tab }) { activate(i) }
        tab.findResults?.findField.selectText(nil)
    }

    /// Loaded documents of every window (one buffer per file, PLAN 3.13), or of this one without a manager.
    private var allDocuments: [Document] { manager?.documents ?? tabs.compactMap(\.document) }

    /// The loaded document, in any window, whose file is `rel` in the folder.
    func openBuffer(_ rel: String) -> Document? {
        guard let f = folder else { return nil }
        return allDocuments.first { d in d.url.flatMap(f.relativePath) == rel }
    }

    /// Open documents in the folder by relative path, from every window: their text is searched instead of the
    /// file (PLAN 3.11).
    func folderBuffers() -> [String: PieceTree] {
        guard let f = folder else { return [:] }
        var out: [String: PieceTree] = [:]
        for d in allDocuments {
            if let url = d.url, let rel = f.relativePath(url) { out[rel] = d.tree }
        }
        return out
    }

    func runFindInFiles(_ view: FindInFilesView) {
        guard let f = folder else { return }
        let search: TextSearch
        do {
            guard let s = try TextSearch(view.query) else { view.status.stringValue = ""; return }
            search = s
        } catch {
            view.status.stringValue = Self.message(error)
            return
        }
        if !f.index.isBuilt { view.status.stringValue = "Indexing the folder…" }
        let start = { [weak self, weak view] in
            guard let self, let view, let f = self.folder else { return }
            view.run(search, root: f.root, files: f.index.snapshot, buffers: self.folderBuffers())
        }
        if f.index.isBuilt { start() } else { pendingFindInFiles = start }
    }

    /// Replace in files (PLAN 3.11): through the open-buffer path. Each file with matches opens as a tab (or uses
    /// its open one) and gets one Replace All, one undo step; nothing is written to disk until the user saves.
    func replaceInFiles(_ view: FindInFilesView) {
        guard let f = folder, let search = view.search, !view.results.isEmpty, !view.isSearching else { return NSSound.beep() }
        guard search.query == view.query else {
            view.status.stringValue = "Find first: the results are for another query."
            return
        }
        let files = view.results.indices.map { view.relativePath(ofResult: $0) }
        let total = view.matchCount
        let alert = NSAlert()
        alert.messageText = "Replace \(total) match\(total == 1 ? "" : "es") in \(files.count) file\(files.count == 1 ? "" : "s")?"
        alert.informativeText = "Each file opens in a tab with the replacements as unsaved changes (one undo step per file). Nothing is saved until you save."
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        if !replaceWithoutAsking { guard alert.runModal() == .alertFirstButtonReturn else { return } }
        let template = view.replacement
        var remaining = files.count
        var replaced = 0
        var failures: [String] = []
        var finished = false
        // Once, when every file is done: completions can run synchronously (a read-only document) or never start
        // (every load failed).
        let finish = { [weak self, weak view] in
            guard remaining == 0, !finished else { return }
            finished = true
            let ok = files.count - failures.count
            view?.status.stringValue = "Replaced \(replaced) in \(ok) file\(ok == 1 ? "" : "s")"
                + (failures.isEmpty ? "" : "; failed: " + failures.prefix(5).joined(separator: ", "))
            self?.onReplaceInFilesDone?(replaced, failures)
        }
        view.status.stringValue = "Replacing…"
        for rel in files {
            let url = f.absoluteURL(rel)
            let doc: Document
            do { doc = try loadedDocument(for: url) } catch {
                failures.append(rel)
                remaining -= 1
                continue
            }
            doc.replaceAll(search, with: template) { [weak self] result in
                remaining -= 1
                if case .success(let n)? = result { replaced += n } else { failures.append(rel) }
                if let m = self?.manager { m.textChanged(doc) } else if doc === self?.activeDocument {
                    self?.editorView.textChanged()
                }
                self?.refresh()
                finish()
            }
        }
        finish()
    }

    /// The document for `url`: its open tab's in any window (loaded now if needed), or a new background tab here.
    func loadedDocument(for url: URL) throws -> Document {
        if index(of: url) == nil, let (wc, _) = manager?.locate(url), wc !== self { return try wc.loadedDocument(for: url) }
        let tab: Tab
        if let i = index(of: url) { tab = tabs[i] } else {
            tab = Tab(url: url)
            add(tab, activate: false, at: findResultsTab.flatMap { t in tabs.firstIndex { $0 === t } } ?? tabs.count)
        }
        let wasLoaded = tab.isLoaded
        let doc = try tab.load()
        if !wasLoaded { prepare(doc, tab) }
        return doc
    }

    /// Opens a find result: the file's tab, with the match selected and centered.
    func openMatch(_ rel: String, _ range: Range<Int>) {
        guard let f = folder else { return }
        // The file may be open in another window: the match is shown there.
        let wc = open([f.absoluteURL(rel)])
        guard let doc = wc.activeDocument, doc.url.flatMap(f.relativePath) == rel else { return }
        let n = doc.tree.byteCount
        doc.buffer.selection = Selection(anchor: min(range.lowerBound, n), head: min(range.upperBound, n))
        wc.editorView.center(offset: min(range.lowerBound, n))
        wc.editorView.selectionChanged()
        wc.window?.makeFirstResponder(wc.editorView)
    }
}

/// The drag handle between the sidebar and the editor.
@MainActor
final class SidebarDivider: NSView {
    var onDrag: ((CGFloat) -> Void)?

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 2, y: 0, width: 1, height: bounds.height).fill()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let sv = superview else { return }
        onDrag?(sv.convert(event.locationInWindow, from: nil).x)
    }
}
