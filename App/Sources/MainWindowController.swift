import AppKit
import EditorCore
import SessionCore

/// A tab: a document, or only its URL (or session record) until first activated (PLAN 3.10, 3.12: lazy loading).
@MainActor
final class Tab {
    /// Stable across sessions; names the tab's snapshot files.
    let id: String
    private(set) var document: Document?
    /// A find-in-files results tab (PLAN 3.11) instead of a document; not part of the session.
    let findResults: FindInFilesView?
    private let pendingURL: URL?
    /// Restored from the session manifest and not loaded yet.
    private(set) var record: TabRecord?
    private let store: SessionStore?
    var viewState = EditorView.ViewState()
    /// Security-scoped bookmark of the document's file and the path it was made for (PLAN 4 File access).
    var bookmark: (path: String, data: Data)?
    /// The snapshot in the last committed session generation, if the buffer has unsaved text (PLAN 5).
    var snapshot: SnapshotRef?
    /// Captured and being written; becomes `snapshot` once its generation is committed.
    var pendingSnapshot: SnapshotRef?
    /// Large tier, in-memory add buffer (an Untitled or small document that became large): the session's copy of
    /// it in `buffers/` and how many bytes are known to be written there. Only new bytes are written each time.
    var sessionAdd: (buffer: AddBuffer, name: String, written: Int)?
    /// Large tier, in-memory original (a small file that became a large document): written once.
    var sessionOriginal: (source: ByteSource, name: String)?

    /// Unsaved text in the session: a text snapshot (small tier) or a journal (large tier, PLAN 5).
    struct SnapshotRef: Sendable {
        let name: String?
        let journal: JournalRecord?
        let length: Int
        /// Buffer version it holds; a newer version needs a new snapshot.
        let version: Int
        /// Session generation that captured it (0: restored), to match a commit to the tab's pending capture.
        var capture: UInt64 = 0
    }

    init(document: Document) {
        id = UUID().uuidString
        self.document = document
        pendingURL = nil
        store = nil
        findResults = nil
    }

    init(url: URL) {
        id = UUID().uuidString
        document = nil
        pendingURL = url
        store = nil
        findResults = nil
    }

    init(findResults: FindInFilesView) {
        id = UUID().uuidString
        document = nil
        pendingURL = nil
        store = nil
        self.findResults = findResults
    }

    /// A tab from the session manifest; `store` locates its snapshot.
    init(record r: TabRecord, store: SessionStore) {
        id = r.id
        record = r
        pendingURL = r.path.map { URL(fileURLWithPath: $0) }
        self.store = store
        findResults = nil
        viewState = EditorView.ViewState(anchor: r.scrollAnchor, yOffset: r.scrollY, scrollX: r.scrollX)
        if let b = r.bookmark, let p = r.path { bookmark = (p, b) }
        // A restored buffer starts at version 0, so this snapshot stays valid until the first edit.
        if r.snapshot != nil || r.journal != nil {
            snapshot = SnapshotRef(name: r.snapshot, journal: r.journal, length: r.snapshotLength ?? r.journal?.length ?? 0,
                                   version: 0)
        }
    }

    var url: URL? { document?.url ?? pendingURL }
    var title: String {
        findResults != nil ? "Find Results" : document?.displayName ?? pendingURL?.lastPathComponent ?? "Untitled"
    }
    var isDirty: Bool { document?.isDirty ?? record?.isDirty ?? false }
    var isLoaded: Bool { document != nil || findResults != nil }

    /// Time the last `load()` took (restore from the session, or open), for measurements.
    private(set) var loadMs: Double?

    func load() throws -> Document {
        if let document { return document }
        let start = Perf.now()
        defer { loadMs = Perf.ms(Perf.now() - start) }
        let d: Document
        if let r = record, let store {
            let (doc, bm) = try Document.restore(r, store: store)
            d = doc
            // The recorded selection holds only for the same text (a snapshot, or the file unchanged on disk);
            // in other text its byte offsets could fall inside a character.
            if d.baseFingerprint == r.fingerprint {
                let n = d.tree.byteCount
                d.buffer.selection = Selection(anchor: min(max(0, r.selectionAnchor), n), head: min(max(0, r.selectionHead), n))
            }
            if let bm, let path = d.url?.path { bookmark = (path, bm) }
            record = nil
        } else {
            guard let url = pendingURL else { throw DocumentError(message: "Nothing to open.", detail: "") }
            d = try Document(url: url)
        }
        document = d
        return d
    }

    /// Closes the document and retires the session's large-tier copies of its buffers.
    func close() {
        findResults?.cancel()
        findResults?.removeFromSuperview()
        document?.close()
        // Never loaded: its journal's original and add buffer are owned by no document.
        let journal = document == nil ? record?.journal : nil
        let names = [sessionAdd?.name, sessionOriginal?.name, journal?.original, journal?.add].compactMap { $0 }
        if !names.isEmpty, let dir = Document.buffersDirectory() {
            for name in names { ContainerFiles.retire(dir.appendingPathComponent(name).path) }
        }
        sessionAdd = nil
        sessionOriginal = nil
    }
}

/// An editor window (PLAN 3.10, 3.13): optional folder sidebar (3.11), custom tab bar, optional find bar, one editor
/// view shared by the window's tabs (or a find-in-files results view), status bar. Each window has its own tabs,
/// folder and find state; `WindowManager` keeps the list of windows and moves tabs between them.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private(set) var tabs: [Tab] = []
    private(set) var activeIndex: Int?
    let editorView: EditorView
    private let tabBar = TabBarView()
    private let statusBar = StatusBarView()
    /// Built on first use: it starts hidden, and building it costs about 14 ms of cold start.
    lazy var findBar: FindBar = makeFindBar()
    private(set) var isFindBarVisible = false
    /// Shown while no tab is active.
    private let placeholder: Document
    private var findTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    private var recountWork: DispatchWorkItem?
    private var countedVersion = -1
    private var countGeneration = 0
    var onClose: (() -> Void)?
    /// All windows (open files are looked up across them; tabs move between them). Nil in tests of one window.
    weak var manager: WindowManager?
    /// The frame outside full screen (the session stores it for a full-screen window).
    private(set) var normalFrame: NSRect?
    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }
    /// Hot exit (PLAN 5): told about every change to tabs, text, selection, scroll and the window frame.
    weak var session: SessionController?
    /// The open folder (PLAN 3.11), one per window.
    var folder: FolderController?
    /// Built when a folder first opens: it starts hidden, and its outline view costs about 8 ms of cold start.
    lazy var sidebar: SidebarView = makeSidebar()
    let divider = SidebarDivider()
    var isSidebarVisible = false
    var sidebarWidth: CGFloat = SidebarView.defaultWidth
    /// A find in files waiting for the first index walk.
    var pendingFindInFiles: (() -> Void)?
    /// Tests and measurements: the folder index changed; Replace in files finished (replacements, failed files).
    var onFolderIndexChange: (() -> Void)?
    var onReplaceInFilesDone: ((Int, [String]) -> Void)?
    /// Tests: Replace in files without the confirmation alert.
    var replaceWithoutAsking = false
    /// Markdown preview pane (PLAN 6), right of the editor; nil while closed.
    var preview: MarkdownPreview?
    /// The editor is being scrolled to follow the preview (no echo back to it).
    var followingPreview = false

    var activeTab: Tab? { activeIndex.map { tabs[$0] } }
    var activeDocument: Document? { activeTab?.document }

    /// Nil when Metal is unavailable.
    static func make() -> MainWindowController? {
        let placeholder = Document()
        guard let view = EditorView(document: placeholder) else { return nil }
        return MainWindowController(editorView: view, placeholder: placeholder)
    }

    private init(editorView view: EditorView, placeholder: Document) {
        editorView = view
        self.placeholder = placeholder
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        // Created at the saved size: resizing a new window to it (setFrameAutosaveName below) cost ~18 ms of cold
        // start. The autosave string starts with the frame: "x y width height ...".
        var rect = NSRect(x: 0, y: 0, width: 1000, height: 720)
        let saved = UserDefaults.standard.string(forKey: "NSWindow Frame MainWindow")?.split(separator: " ").compactMap { Double($0) }
        if let n = saved, n.count >= 4 {
            rect = NSWindow.contentRect(forFrameRect: NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), styleMask: style)
        }
        let window = NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 400, height: 240)
        let content = ContentView()
        window.contentView = content
        super.init(window: window)
        content.controller = self
        content.registerForDraggedTypes([.fileURL])
        for v in [divider, tabBar, editorView, statusBar] as [NSView] { content.addSubview(v) }
        divider.isHidden = true
        window.initialFirstResponder = editorView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("MainWindow")

        tabBar.onSelect = { [weak self] i in self?.activate(i) }
        tabBar.onClose = { [weak self] i in self?.closeTab(at: i) }
        tabBar.onMove = { [weak self] from, to in self?.moveTab(from: from, to: to) }
        tabBar.draggableID = { [weak self] i in
            guard let self, self.manager != nil, self.tabs.indices.contains(i), self.tabs[i].findResults == nil else { return nil }
            return self.tabs[i].id
        }
        tabBar.onDropTab = { [weak self] id, i in
            guard let self, let m = self.manager, let (_, tab) = m.locate(tabID: id) else { return }
            m.move(tab, to: self, at: i)
        }
        tabBar.onTearOff = { [weak self] id, p in
            guard let self, let m = self.manager, let (source, tab) = m.locate(tabID: id) else { return }
            let topLeft = NSPoint(x: p.x - 60, y: p.y + 20)
            // The only tab of a window without a folder: move the window instead of making another one.
            if source.tabs.count == 1, source.folder == nil, let w = source.window {
                w.setFrameTopLeftPoint(topLeft)
                return
            }
            m.moveToNewWindow(tab, topLeft: topLeft)
        }
        editorView.onStateChange = { [weak self] in self?.editorStateChanged() }
        editorView.onViewportChange = { [weak self] in
            self?.session?.noteChange()
            self?.editorViewportChanged()
        }
        editorView.onHighlightTooExpensive = { [weak self] in
            guard let self else { return }
            self.editorView.findHighlight = nil
            // The count's own verdict on the pattern says more; keep it if it came first.
            if self.findBar.countLabel.stringValue != Self.tooExpensiveMessage {
                self.findBar.countLabel.stringValue = "Too expensive to highlight"
            }
        }
        editorView.showMinimap = Preferences.showMinimap
        editorView.showLineNumbers = Preferences.showLineNumbers
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged(_:)),
                                               name: Preferences.didChange, object: nil)
        divider.onDrag = { [weak self] x in
            guard let self else { return }
            self.sidebarWidth = min(max(120, x), max(120, (self.window?.contentView?.bounds.width ?? 800) - 300))
            self.window?.contentView?.needsLayout = true
            self.session?.noteChange()
        }
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func makeSidebar() -> SidebarView {
        let bar = SidebarView()
        bar.isHidden = true
        window?.contentView?.addSubview(bar, positioned: .below, relativeTo: divider)
        setUpSidebarActions(bar)
        return bar
    }

    private func makeFindBar() -> FindBar {
        let bar = FindBar()
        bar.isHidden = true
        window?.contentView?.addSubview(bar, positioned: .below, relativeTo: editorView)
        bar.onChange = { [weak self] in self?.searchChanged() }
        bar.onFind = { [weak self] forward in self?.find(forward: forward) }
        bar.onClose = { [weak self] in self?.closeFindBar(nil) }
        bar.onSelectAll = { [weak self] in self?.selectAllMatches(nil) }
        bar.onReplace = { [weak self] in self?.replace(nil) }
        bar.onReplaceAll = { [weak self] in self?.replaceAll(nil) }
        bar.onLayoutChange = { [weak self] in self?.window?.contentView?.needsLayout = true }
        return bar
    }

    /// Also the drop target for files and folders from Finder, anywhere in the window: they open in this window.
    private final class ContentView: NSView {
        weak var controller: MainWindowController?

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            controller?.manager != nil && !urls(sender).isEmpty ? .copy : []
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let urls = urls(sender)
            guard !urls.isEmpty else { return false }
            // After the drag ends: opening a folder may ask, and a modal alert would block Finder's drag.
            DispatchQueue.main.async { [weak controller] in
                guard let controller else { return }
                NSApp.activate()
                controller.manager?.open(urls, in: controller)
            }
            return true
        }

        private func urls(_ info: NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }

        override func layout() {
            super.layout()
            controller?.layoutContent(bounds)
        }
    }

    fileprivate func layoutContent(_ b: NSRect) {
        var x: CGFloat = 0
        if isSidebarVisible {
            let w = min(sidebarWidth, max(0, b.width - 200))
            sidebar.frame = NSRect(x: 0, y: 0, width: w, height: b.height)
            divider.frame = NSRect(x: w - 2, y: 0, width: 5, height: b.height)
            x = w
        }
        let width = max(0, b.width - x)
        var top = b.maxY
        tabBar.frame = NSRect(x: x, y: top - TabBarView.height, width: width, height: TabBarView.height)
        top -= TabBarView.height
        let resultsTop = top
        if isFindBarVisible {
            findBar.frame = NSRect(x: x, y: top - findBar.height, width: width, height: findBar.height)
            top -= findBar.height
        }
        statusBar.frame = NSRect(x: x, y: 0, width: width, height: StatusBarView.height)
        var editorWidth = width
        if let p = preview {
            editorWidth = (width / 2).rounded()
            p.frame = NSRect(x: x + editorWidth + 1, y: StatusBarView.height, width: max(0, width - editorWidth - 1),
                             height: max(0, top - StatusBarView.height))
        }
        editorView.frame = NSRect(x: x, y: StatusBarView.height, width: editorWidth, height: max(0, top - StatusBarView.height))
        if let r = activeTab?.findResults {
            r.frame = NSRect(x: x, y: StatusBarView.height, width: editorWidth, height: max(0, resultsTop - StatusBarView.height))
        }
        layoutPalette()
    }

    // MARK: Tabs

    /// Index of the tab showing `url`, comparing resolved file paths.
    func index(of url: URL) -> Int? {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return tabs.firstIndex { $0.url.map { $0.resolvingSymlinksInPath().standardizedFileURL.path == path } ?? false }
    }

    /// Adds `tab` at `index`, or after the active one. An untouched empty Untitled tab is replaced, as in TextEdit.
    func add(_ tab: Tab, activate: Bool, at index: Int? = nil) {
        if tabs.count == 1, let only = tabs.first, let d = only.document, d.url == nil, !d.isDirty, d.tree.byteCount == 0,
           tab.url != nil {
            only.close()
            tabs.removeAll()
            activeIndex = nil
        }
        let at = index.map { min(max(0, $0), tabs.count) } ?? activeIndex.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: at)
        if let a = activeIndex, a >= at { activeIndex = a + 1 }
        if let d = tab.document { prepare(d, tab) }
        if activate { self.activate(at) } else { refresh() }
    }

    func prepare(_ doc: Document, _ tab: Tab) {
        doc.onStateChange = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.refresh()
            if tab === self.activeTab, let d = tab.document, d.hasExternalConflict { self.askAboutConflict(d) }
        }
        // A background transcode failed: the tab has nothing to show.
        doc.onLoadFailed = { [weak self, weak tab, weak doc] error in
            guard let self, let tab, let doc else { return }
            self.presentError(error)
            if doc.tree.byteCount == 0 && !doc.isDirty, let i = self.tabs.firstIndex(where: { $0 === tab }) {
                self.closeTab(at: i)
            }
        }
    }

    func activate(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        if let a = activeIndex, a != i, tabs.indices.contains(a), tabs[a].findResults == nil { tabs[a].viewState = editorView.viewState }
        let tab = tabs[i]
        if let results = tab.findResults {
            activeIndex = i
            closeFindBar(nil)
            editorView.setDocument(placeholder, state: .init())
            showResultsView(results)
            updatePreview()
            refresh()
            session?.flush()
            return
        }
        showResultsView(nil)
        let wasLoaded = tab.isLoaded
        let doc: Document
        do {
            doc = try tab.load()
        } catch {
            tabs.remove(at: i)
            if let a = activeIndex, a >= i { activeIndex = tabs.isEmpty ? nil : max(0, a - 1) }
            presentError(error)
            if tabs.isEmpty { closeLastTab() } else if activeIndex == nil { activate(min(i, tabs.count - 1)) } else { refresh() }
            return
        }
        if !wasLoaded { prepare(doc, tab) }
        activeIndex = i
        editorView.setDocument(doc, state: tab.viewState)
        updatePreview()
        if isFindBarVisible { updateSearch() } else { editorView.findHighlight = nil }
        refresh()
        if !isFindBarVisible || window?.firstResponder !== findBar.field.currentEditor() { window?.makeFirstResponder(editorView) }
        if doc.hasExternalConflict { askAboutConflict(doc) }
        session?.flush()            // PLAN 5: also on tab switch
    }

    func moveTab(from: Int, to: Int) {
        guard tabs.indices.contains(from), tabs.indices.contains(to) else { return }
        let activeTab = self.activeTab
        tabs.insert(tabs.remove(at: from), at: to)
        activeIndex = activeTab.flatMap { t in tabs.firstIndex { $0 === t } }
        refresh()
    }

    /// Removes `tab` without closing it: it moves to another window with its buffer as-is (PLAN 3.13). Like
    /// closing, removing the last tab closes the window unless it has a folder.
    func detach(_ tab: Tab) {
        guard let i = tabs.firstIndex(where: { $0 === tab }) else { return }
        let wasActive = i == activeIndex
        if wasActive { tab.viewState = editorView.viewState }
        tabs.remove(at: i)
        if tabs.isEmpty { return closeLastTab() }
        if let a = activeIndex {
            if wasActive {
                activeIndex = nil
                activate(min(i, tabs.count - 1))
            } else if a > i {
                activeIndex = a - 1
            }
        }
        refresh()
    }

    /// Closes tab `i`, asking to save unsaved changes. Closing the last tab closes the window.
    @discardableResult
    func closeTab(at i: Int) -> Bool {
        guard tabs.indices.contains(i) else { return false }
        let tab = tabs[i]
        // confirmDiscard activates a dirty background tab; closing it returns to the tab that was active.
        let previous = activeTab
        guard confirmDiscard(tab) else { return false }
        // A restored tab that failed to load was already removed by activate.
        guard let at = tabs.firstIndex(where: { $0 === tab }) else { refresh(); return true }
        tab.close()
        tabs.remove(at: at)
        if tabs.isEmpty {
            closeLastTab()
            return true
        }
        if let a = activeIndex {
            if a == at {
                activeIndex = nil
                let back = previous.flatMap { p in p === tab ? nil : tabs.firstIndex { $0 === p } }
                activate(back ?? min(at, tabs.count - 1))
            }
            else if a > at { activeIndex = a - 1 }
        }
        refresh()
        return true
    }

    /// The last tab closed: the window closes, unless it has a folder (it stays, showing the sidebar).
    private func closeLastTab() {
        activeIndex = nil
        showResultsView(nil)
        editorView.setDocument(placeholder, state: .init())
        updatePreview()
        if folder == nil { window?.close() } else { refresh() }
    }

    /// Shows `view` (a results tab) in place of the editor, or the editor again (nil).
    private func showResultsView(_ view: FindInFilesView?) {
        for t in tabs { if let r = t.findResults, r !== view { r.isHidden = true } }
        editorView.isHidden = view != nil
        if let view {
            if view.superview == nil { window?.contentView?.addSubview(view, positioned: .below, relativeTo: palette) }
            view.isHidden = false
            window?.contentView?.needsLayout = true
            window?.makeFirstResponder(view.findField)
        }
    }

    /// For a dirty tab: Save, Don't Save or Cancel. Returns false on Cancel or a failed save.
    func confirmDiscard(_ tab: Tab) -> Bool {
        guard tab.isDirty else { return true }
        // Activating also loads a restored tab that still has its unsaved text only in the session.
        if let i = tabs.firstIndex(where: { $0 === tab }), i != activeIndex { activate(i) }
        guard let doc = tab.document else { return true }
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes made to “\(doc.displayName)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save(tab, choosingLocation: false)
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    /// Asks about every dirty tab (quit, window close). False if the user cancelled.
    func confirmCloseAll() -> Bool {
        for tab in tabs where tab.isDirty { if !confirmDiscard(tab) { return false } }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmCloseAll() }

    func windowDidMove(_ notification: Notification) { frameChanged() }
    func windowDidResize(_ notification: Notification) { frameChanged() }

    private func frameChanged() {
        if !isFullScreen, let w = window, !w.isMiniaturized { normalFrame = w.frame }
        session?.noteChange()
    }

    func windowDidBecomeMain(_ notification: Notification) { manager?.noteMain(self) }

    func windowWillEnterFullScreen(_ notification: Notification) { normalFrame = window?.frame }
    func windowDidEnterFullScreen(_ notification: Notification) {
        session?.noteChange()
        manager?.fullScreenTransitionEnded()
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { manager?.fullScreenTransitionEnded() }
    func windowDidExitFullScreen(_ notification: Notification) { session?.noteChange() }

    // PLAN 3.13: a minimized or fully covered window gives its drawables back; they come back when it shows.
    func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
    func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
    func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

    private func updateVisibility() {
        guard let w = window else { return }
        editorView.isHiddenFromScreen = w.isMiniaturized || !w.occlusionState.contains(.visible)
    }

    /// The active tab's scroll position lives in the editor view; copy it to the tab (session capture, tab switch).
    func storeActiveViewState() {
        if let a = activeIndex, tabs.indices.contains(a) { tabs[a].viewState = editorView.viewState }
    }

    func windowWillClose(_ notification: Notification) {
        closePreview()
        for tab in tabs { tab.close() }
        folder?.close()
        tabs.removeAll()
        activeIndex = nil
        findTask?.cancel()
        countTask?.cancel()
        session?.noteChange()
        onClose?()
    }

    // MARK: State

    private func editorStateChanged() {
        refresh()
        preview?.textChanged()
        if isFindBarVisible, let doc = activeDocument, doc.buffer.version != countedVersion { scheduleRecount() }
    }

    /// Updates tab bar, window title and status bar from the active document.
    func refresh() {
        tabBar.items = tabs.map { .init(title: $0.title, isDirty: $0.isDirty, toolTip: $0.url?.path) }
        tabBar.activeIndex = activeIndex
        guard let window else { return }
        let doc = activeDocument
        let title = activeTab?.title ?? folder?.name ?? "CleanerEdit"
        window.title = folder.map { f in activeTab == nil ? f.name : title + " — " + f.name } ?? title
        window.representedURL = doc?.url
        window.isDocumentEdited = doc?.isDirty ?? false
        statusBar.update(left: doc.map(positionText) ?? "", right: doc.map(fileText) ?? "")
        session?.noteChange()
    }

    private func positionText(_ doc: Document) -> String {
        let sel = doc.buffer.selection
        let (line, col) = doc.buffer.lineAndColumn(at: sel.head)
        var s = "Ln \(line.map(String.init) ?? "—"), Col \(col.map(String.init) ?? "—")"
        if !sel.isEmpty {
            let r = sel.range
            s += r.count <= EditBuffer.columnScanLimit ? "   \(doc.tree.scalarCount(r)) selected" : "   \(r.count) bytes selected"
        }
        return s
    }

    private func fileText(_ doc: Document) -> String {
        var parts: [String] = []
        // The encoding being converted from is not known yet (`doc.encoding` is the previous or default one).
        if let p = doc.loadProgress { parts.append("Converting… \(Int(p * 100))%") }
        if let p = doc.saveProgress { parts.append("Saving… \(Int(p * 100))%") }
        if let p = doc.replaceProgress { parts.append("Replacing… \(Int(p * 100))%") }
        if doc.isSourceDamaged { parts.append("File truncated by another app — can’t save") }
        if doc.isReadOnly { parts.append("Read-only") }
        if doc.isMissingOnDisk { parts.append("Deleted on disk") }
        if doc.hasExternalConflict { parts.append("Changed on disk") }
        if doc.isLarge { parts.append(doc.isUncloned ? "Large file (not cloned)" : "Large file") }
        if let syntax = doc.syntax {
            let off = doc.tree.byteCount > Highlighter.sizeLimit || doc.isReadOnly
            parts.append(off ? "\(syntax.displayName) (not highlighted)" : syntax.displayName)
        } else {
            parts.append("Plain Text")
        }
        let le = doc.lineEndings
        parts.append(le.isMixed ? "Mixed (\(le.majority.displayName))" : le.majority.displayName)
        parts.append(doc.encoding.displayName)
        return parts.joined(separator: "   ")
    }

    private var conflictSheetShown = false

    private func askAboutConflict(_ doc: Document) {
        guard let window, !conflictSheetShown else { return }
        conflictSheetShown = true
        let alert = NSAlert()
        alert.messageText = "“\(doc.displayName)” changed on disk."
        alert.informativeText = "Keep your unsaved version, reload the file (Undo brings your changes back), "
            + "or open both: your version moves to a new Untitled tab and this tab reloads."
        alert.addButton(withTitle: "Keep My Changes")
        alert.addButton(withTitle: "Reload")
        alert.addButton(withTitle: "Open Both")
        alert.beginSheetModal(for: window) { [weak self, weak doc] response in
            MainActor.assumeIsolated {
                self?.conflictSheetShown = false
                guard let self, let doc else { return }
                self.resolveConflict(doc, response == .alertSecondButtonReturn ? .reload
                                     : response == .alertThirdButtonReturn ? .openBoth : .keepMine)
            }
        }
    }

    enum ConflictChoice { case keepMine, reload, openBoth }

    func resolveConflict(_ doc: Document, _ choice: ConflictChoice) {
        switch choice {
        case .keepMine:
            doc.keepBufferAfterConflict()
        case .reload, .openBoth:
            if choice == .openBoth, let i = tabs.firstIndex(where: { $0.document === doc }) {
                add(Tab(document: Document(untitled: doc.tree, encoding: doc.encoding)), activate: false, at: i + 1)
            }
            do { try doc.reload() } catch { presentError(error) }
        }
    }

    // MARK: Saving

    /// Saves `tab`; Untitled documents (and Save As) go through NSSavePanel, which grants sandbox access to the
    /// chosen location (PLAN 4). Unrepresentable characters offer UTF-8 instead. `background` streams a large
    /// document's write off the main thread (Save from the menu); closing and quitting save synchronously.
    @discardableResult
    func save(_ tab: Tab, choosingLocation: Bool, background: Bool = false) -> Bool {
        guard let doc = tab.document else { return true }       // unloaded tabs have no changes
        var target = doc.url
        if choosingLocation || target == nil {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = doc.displayName == "Untitled" ? "Untitled.txt" : doc.displayName
            panel.allowsOtherFileTypes = true
            guard panel.runModal() == .OK, let url = panel.url else { return false }
            target = url
        }
        if background, doc.isLarge {
            let version = doc.buffer.version
            doc.saveInBackground(to: target) { [weak self, weak tab] error in
                guard let self else { return }
                if let e = error as? DocumentError, e.unrepresentableOffset != nil, let tab, let doc = tab.document {
                    // The offset is in the text that was saved; select it only if the text is still that.
                    if self.offerUTF8(e, doc, tab, select: doc.buffer.version == version) {
                        self.saveAsUTF8InBackground(tab, to: target)
                    }
                } else if let error {
                    self.presentError(error)
                }
                self.refresh()
            }
            return true
        }
        do {
            try doc.save(to: target)
        } catch let e as DocumentError where e.unrepresentableOffset != nil {
            guard offerUTF8(e, doc, tab) else { return false }
            do { try doc.save(to: target, encoding: .utf8) } catch { presentError(error); return false }
        } catch {
            presentError(error)
            return false
        }
        refresh()
        return true
    }

    private func saveAsUTF8InBackground(_ tab: Tab, to target: URL?) {
        tab.document?.saveInBackground(to: target, encoding: .utf8) { [weak self] error in
            if let error { self?.presentError(error) }
            self?.refresh()
        }
    }

    /// The text has a character the encoding cannot hold: select it and offer UTF-8. True to save as UTF-8.
    private func offerUTF8(_ e: DocumentError, _ doc: Document, _ tab: Tab, select: Bool = true) -> Bool {
        let alert = NSAlert()
        alert.messageText = e.message
        alert.informativeText = "Save it as UTF-8 instead? The first character that does not fit is selected."
        alert.addButton(withTitle: "Save as UTF-8")
        alert.addButton(withTitle: "Cancel")
        if select, let o = e.unrepresentableOffset, tab === activeTab {
            doc.buffer.selection = Selection(anchor: o, head: doc.buffer.nextCaret(after: o))
            editorView.selectionChanged()
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func saveDocument(_ sender: Any?) { if let t = activeTab { save(t, choosingLocation: false, background: true) } }
    @objc func saveDocumentAs(_ sender: Any?) { if let t = activeTab { save(t, choosingLocation: true, background: true) } }
    @objc func closeTab(_ sender: Any?) { if let i = activeIndex { closeTab(at: i) } }
    /// Window › Move Tab to New Window (PLAN 3.13), the menu form of dragging a tab out.
    @objc func moveTabToNewWindow(_ sender: Any?) { if let t = activeTab { manager?.moveToNewWindow(t) } }
    @objc func selectNextTab(_ sender: Any?) { if let i = activeIndex, tabs.count > 1 { activate((i + 1) % tabs.count) } }
    @objc func selectPreviousTab(_ sender: Any?) {
        if let i = activeIndex, tabs.count > 1 { activate((i + tabs.count - 1) % tabs.count) }
    }

    /// Reopen with Encoding (PLAN 3.9). The reload is one undo step, so nothing is lost.
    @objc func reopenWithEncoding(_ sender: NSMenuItem) {
        guard let doc = activeDocument, doc.url != nil else { return }
        let enc = TextEncoding.allCases[sender.tag]
        do { try doc.reload(encoding: enc) } catch { presentError(error) }
    }

    // MARK: Find and replace (PLAN 3.8)

    private var compiled: (query: SearchQuery, search: TextSearch?, error: String?)?

    var currentQuery: SearchQuery {
        SearchQuery(findBar.field.stringValue, isRegex: findBar.isRegex, caseSensitive: findBar.caseSensitive)
    }

    /// The find bar's search, compiled once per query. Nil for an empty or invalid pattern.
    var currentSearch: TextSearch? {
        let q = currentQuery
        if compiled?.query != q {
            do { compiled = (q, try TextSearch(q), nil) } catch {
                compiled = (q, nil, Self.message(error))
            }
        }
        return compiled?.search
    }

    var replacementTemplate: ReplacementTemplate {
        findBar.isRegex ? ReplacementTemplate(regex: findBar.replaceField.stringValue)
                        : ReplacementTemplate(literal: findBar.replaceField.stringValue)
    }

    static let tooExpensiveMessage = "Pattern too expensive"

    static func message(_ error: Error) -> String {
        switch error as? PCRE2Regex.Error {
        case .compile(let message, let offset)?: return "Invalid pattern at \(offset): \(message)"
        case .tooExpensive?: return tooExpensiveMessage
        case .matchFailed(let code)?: return "Search failed (\(code))"
        case nil: return error.localizedDescription
        }
    }

    @objc func showFindBar(_ sender: Any?) {
        // Seeds the field from the selection only when opening: with the bar open the selection is usually a match.
        if !isFindBarVisible, let doc = activeDocument {
            let r = doc.buffer.selection.range
            if !r.isEmpty, r.count < 1000 {
                let bytes = doc.tree.copyBytes(r)
                if !bytes.contains(10) {
                    setFindText(String(decoding: bytes, as: UTF8.self))
                }
            }
        }
        setFindBarVisible(true)
        window?.makeFirstResponder(findBar.field)
        findBar.field.selectText(nil)
        updateSearch()
    }

    @objc func showFindAndReplace(_ sender: Any?) {
        findBar.setReplaceVisible(true)
        showFindBar(sender)
    }

    @objc func closeFindBar(_ sender: Any?) {
        guard isFindBarVisible else { return }
        setFindBarVisible(false)
        findTask?.cancel()
        countTask?.cancel()
        editorView.findHighlight = nil
        window?.makeFirstResponder(editorView)
    }

    @objc func findNext(_ sender: Any?) { find(forward: true) }
    @objc func findPrevious(_ sender: Any?) { find(forward: false) }

    @objc func useSelectionForFind(_ sender: Any?) {
        guard let doc = activeDocument, !doc.buffer.selection.isEmpty, doc.buffer.selection.range.count <= 4096 else { return }
        setFindText(String(decoding: doc.tree.copyBytes(doc.buffer.selection.range), as: UTF8.self))
        if isFindBarVisible { updateSearch() }
    }

    /// Puts selected text in the find field, escaped when the search is a regex.
    private func setFindText(_ text: String) {
        findBar.field.stringValue = findBar.isRegex ? Self.escapeRegex(text) : text
    }

    static func escapeRegex(_ s: String) -> String {
        var out = ""
        for c in s {
            if "\\^$.|?*+()[]{}".contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }

    private func setFindBarVisible(_ visible: Bool) {
        isFindBarVisible = visible
        findBar.isHidden = !visible
        if !visible { findBar.setReplaceVisible(false) }
        window?.contentView?.needsLayout = true
    }

    /// Typing in the find field: highlight, recount and select the first match from the selection start.
    private func searchChanged() {
        updateSearch()
        find(forward: true, incremental: true)
    }

    /// Highlights and recounts matches of the current find string.
    private func updateSearch() {
        editorView.findHighlight = currentSearch
        recount()
    }

    /// Searches off the main thread on the current snapshot, outward from the cursor; the result is applied only
    /// if the text and tab are unchanged (PLAN 3.12: no work proportional to file size on the main thread).
    func find(forward: Bool, incremental: Bool = false) {
        guard let search = currentSearch, let doc = activeDocument else { return }
        let tree = doc.tree, version = doc.buffer.version, sel = doc.buffer.selection.range
        let from = incremental || !forward ? sel.lowerBound : sel.upperBound
        findTask?.cancel()
        findTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { () throws -> Range<Int>? in
                guard forward else { return try search.previous(in: tree, before: from, isCancelled: { Task.isCancelled }) }
                let n = tree.byteCount
                let r = try search.next(in: tree, from: min(from, n), isCancelled: { Task.isCancelled })
                // Step past an empty match at the caret (the one found last time), not past a match starting there.
                guard !incremental, let r, r.isEmpty, r == sel else { return r }
                return try search.next(in: tree, from: from < n ? from + 1 : 0, isCancelled: { Task.isCancelled })
            }
            await MainActor.run {
                guard let self, !Task.isCancelled, doc === self.activeDocument, doc.buffer.version == version else { return }
                switch result {
                case .failure(let e):
                    self.findBar.countLabel.stringValue = Self.message(e)
                case .success(nil):
                    if !incremental { NSSound.beep() }
                case .success(let r?):
                    doc.buffer.selection = Selection(anchor: r.lowerBound, head: r.upperBound)
                    self.editorView.selectionChanged()
                }
            }
        }
    }

    /// Option-Return in the find field: every match becomes a selection (multiple cursors).
    @objc func selectAllMatches(_ sender: Any?) {
        guard let search = currentSearch, activeDocument != nil else { return }
        editorView.selectMatches(of: search) { [weak self] n in
            guard let self else { return }
            if let n { self.findBar.countLabel.stringValue = "\(n) selected" }
            self.window?.makeFirstResponder(self.editorView)
        }
    }

    /// Replaces the selection if it is a match, then finds the next one.
    @objc func replace(_ sender: Any?) {
        guard let search = currentSearch, let doc = activeDocument else { return }
        guard doc.isEditable else { return NSSound.beep() }
        let sel = doc.buffer.selection.range
        do {
            if !sel.isEmpty, let bytes = try search.replacement(for: sel, in: doc.tree, with: replacementTemplate) {
                doc.buffer.replace(sel, with: bytes, name: "Replace")
                editorView.textChanged()
            }
        } catch {
            findBar.countLabel.stringValue = Self.message(error)
            return
        }
        find(forward: true)
    }

    /// Replace All (PLAN 3.8): in the background, one undo step; the document is read-only until it finishes.
    @objc func replaceAll(_ sender: Any?) {
        // Pressed again while it runs: cancel.
        if let doc = activeDocument, doc.replaceProgress != nil { return doc.cancelReplaceAll() }
        guard let search = currentSearch, let doc = activeDocument else { return }
        guard doc.isEditable else { return NSSound.beep() }
        countTask?.cancel()
        countGeneration += 1                   // drops "N+ matches" updates the cancelled count already queued
        findBar.countLabel.stringValue = "Replacing…"
        doc.replaceAll(search, with: replacementTemplate) { [weak self, weak doc] result in
            guard let self else { return }
            switch result {
            case .success(let n)?:
                self.findBar.countLabel.stringValue = n == 0 ? "Not found" : n == 1 ? "Replaced 1" : "Replaced \(n)"
                if n > 0, doc === self.activeDocument { self.editorView.textChanged() }
            case .failure(let e)?:
                self.findBar.countLabel.stringValue = Self.message(e)
            case nil:
                self.findBar.countLabel.stringValue = "Cancelled"
            }
            self.refresh()
        }
    }

    private func scheduleRecount() {
        recountWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.recount() } }
        recountWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Counts all matches in parallel in the background (cancelable). The label shows "N+" while chunks come in.
    private func recount() {
        countTask?.cancel()
        guard let search = currentSearch, let doc = activeDocument else {
            findBar.countLabel.stringValue = compiled?.error ?? ""
            return
        }
        let tree = doc.tree, cursor = doc.buffer.selection.head
        countedVersion = doc.buffer.version
        countGeneration += 1
        let generation = countGeneration
        findBar.countLabel.stringValue = "…"
        countTask = Task.detached(priority: .utility) { [weak self] in
            // Progress goes to the main thread at most every 100 ms.
            let last = SharedFraction()
            var result: Result<Int?, Error>
            do {
                result = .success(try await search.count(in: tree, from: cursor, progress: { n in
                    let now = CACurrentMediaTime()
                    guard now - last.value > 0.1 else { return }
                    last.set(now)
                    Task { @MainActor in
                        guard let self, self.countGeneration == generation else { return }
                        self.findBar.countLabel.stringValue = "\(n)+ matches"
                    }
                }))
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.countGeneration == generation else { return }
                self.countGeneration += 1          // late progress updates are dropped
                switch result {
                case .success(let n?): self.findBar.countLabel.stringValue = n == 0 ? "Not found" : n == 1 ? "1 match" : "\(n) matches"
                case .success(nil): break
                case .failure(let e): self.findBar.countLabel.stringValue = Self.message(e)
                }
            }
        }
    }

    // MARK: Command palette and Go to Line (PLAN 3.10)

    private var palette: CommandPalette?
    /// While the palette is open: a click anywhere else in the window closes it (the click still goes through).
    private var paletteClickMonitor: Any?

    @objc func showCommandPalette(_ sender: Any?) { openPalette("", mode: .commands) }
    @objc func goToLine(_ sender: Any?) { openPalette(":", mode: .commands) }
    @objc func goToHeading(_ sender: Any?) { openPalette("#", mode: .commands) }

    func openPalette(_ text: String, mode: CommandPalette.Mode = .commands) {
        let p = palette ?? CommandPalette()
        p.controller = self
        if palette == nil {
            palette = p
            window?.contentView?.addSubview(p)
        }
        p.isHidden = false
        p.open(with: text, mode: mode)
        layoutPalette()
        if paletteClickMonitor == nil {
            paletteClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] e in
                MainActor.assumeIsolated { self?.closePaletteIfOutside(e) }
                return e
            }
        }
    }

    func closePaletteIfOutside(_ e: NSEvent) {
        guard let p = palette, !p.isHidden, e.windowNumber == window?.windowNumber else { return }
        if !p.bounds.contains(p.convert(e.locationInWindow, from: nil)) { closePalette() }
    }

    /// The folder index changed while the palette lists files.
    func paletteIndexChanged() { palette?.indexChanged() }

    func closePalette() {
        if let m = paletteClickMonitor { NSEvent.removeMonitor(m) }
        paletteClickMonitor = nil
        guard let p = palette, !p.isHidden else { return }
        p.isHidden = true
        window?.makeFirstResponder(editorView)
    }

    var isPaletteVisible: Bool { palette.map { !$0.isHidden } ?? false }

    func layoutPalette() {
        guard let p = palette, !p.isHidden, let content = window?.contentView else { return }
        let b = content.bounds
        let x0 = isSidebarVisible ? sidebar.frame.maxX : 0
        let w = min(640, b.width - x0 - 40), h = min(p.preferredHeight, b.height - TabBarView.height - 20)
        p.frame = NSRect(x: x0 + (b.width - x0 - w) / 2, y: b.maxY - TabBarView.height - 8 - h, width: w, height: h)
    }

    func runPaletteItem(_ item: CommandPalette.Item) {
        switch item.action {
        case .none:
            return NSSound.beep()
        case .menu(let m):
            closePalette()
            guard let action = m.action else { return }
            // Validate like the menu would, with the object that will handle it: a disabled command (Save while
            // loading) must not run.
            var responder = window?.firstResponder
            while let r = responder, !r.responds(to: action) { responder = r.nextResponder }
            let handler: Any? = m.target ?? responder ?? NSApp.target(forAction: action, to: nil, from: m)
            if let v = handler as? NSMenuItemValidation, !v.validateMenuItem(m) { return NSSound.beep() }
            // Through this window's responder chain first: it need not be the key window.
            if m.target == nil, window?.firstResponder?.tryToPerform(action, with: m) == true { return }
            if !NSApp.sendAction(action, to: m.target, from: m) { NSSound.beep() }
        case .tab(let i):
            closePalette()
            activate(i)
        case .file(let rel):
            closePalette()
            if let f = folder { open([f.absoluteURL(rel)]) }
        case .line(let line, let column):
            closePalette()
            goTo(line: line, column: column)
        case .offset(let o):
            closePalette()
            guard let doc = activeDocument else { return }
            doc.buffer.setCaret(min(o, doc.tree.byteCount))
            editorView.center(offset: o)
            editorView.selectionChanged()
        }
    }

    /// Puts the caret at 1-based `line` (and code point `column`) and centers it (PLAN 7: < 16 ms in 1 GB).
    func goTo(line: Int, column: Int? = nil) {
        guard let doc = activeDocument, doc.tree.newlinesKnown else { return NSSound.beep() }
        let tree = doc.tree
        let start = tree.lineStart(max(0, min(line - 1, tree.newlineCount)))
        let o = column.map { editorView.offset(inLineStartingAt: start, column: max(0, $0 - 1)) } ?? start
        doc.buffer.setCaret(o)
        editorView.center(offset: o)
        editorView.selectionChanged()
    }

    // MARK: Minimap (PLAN 3.4)

    /// View › Show Minimap: the setting, so every window follows.
    @objc func toggleMinimap(_ sender: Any?) {
        Preferences.showMinimap = !editorView.showMinimap
    }

    /// View › Word Wrap: for the document shown (Markdown wraps by default).
    @objc func toggleWordWrap(_ sender: Any?) {
        guard let doc = activeDocument else { return }
        doc.softWrapOverride = !doc.softWrap
        editorView.updateWrapping()
    }

    /// View › Show Line Numbers: the setting, so every window follows.
    @objc func toggleLineNumbers(_ sender: Any?) {
        Preferences.showLineNumbers = !editorView.showLineNumbers
    }

    @objc func preferencesChanged(_ note: Notification) {
        editorView.showMinimap = Preferences.showMinimap
        editorView.showLineNumbers = Preferences.showLineNumbers
        editorView.updateFont()
    }

    // MARK: Syntax (PLAN 3.7)

    /// Syntax menu tags (MainMenu): -2 Automatic, -1 Plain Text, else the language's index.
    private static func syntaxOverride(tag: Int) -> SyntaxLanguage?? {
        switch tag {
        case -2: nil
        case -1: .some(nil)
        default: .some(SyntaxLanguage.allCases[tag])
        }
    }

    @objc func setSyntax(_ sender: NSMenuItem) {
        guard let doc = activeDocument else { return }
        doc.syntaxOverride = Self.syntaxOverride(tag: sender.tag)
        updatePreview()
        editorView.minimap.invalidate()
        editorView.needsDisplay = true
    }

    /// Memory pressure (PLAN 3.12): syntax trees of the tabs not shown are dropped.
    func dropInactiveHighlighting() {
        for t in tabs where t !== activeTab { t.document?.dropHighlighting() }
    }

    // MARK: Validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)):
            return activeDocument.map { !$0.isSaving && $0.loadProgress == nil } ?? false
        case #selector(closeTab(_:)):
            return activeTab != nil         // a Find Results tab has no document
        case #selector(showFindBar(_:)), #selector(showFindAndReplace(_:)):
            return activeDocument != nil
        case #selector(findNext(_:)), #selector(findPrevious(_:)), #selector(selectAllMatches(_:)):
            return activeDocument != nil && currentSearch != nil
        case #selector(replace(_:)), #selector(replaceAll(_:)):
            return (activeDocument?.isEditable ?? false) && currentSearch != nil
        case #selector(toggleMinimap(_:)):
            item.state = editorView.showMinimap ? .on : .off
            return true
        case #selector(toggleLineNumbers(_:)):
            item.state = editorView.showLineNumbers ? .on : .off
            return true
        case #selector(toggleWordWrap(_:)):
            item.state = activeDocument?.softWrap == true ? .on : .off
            return activeDocument != nil
        case #selector(toggleMarkdownPreview(_:)):
            item.title = preview == nil ? "Show Markdown Preview" : "Hide Markdown Preview"
            return preview != nil || activeDocument?.syntax == .markdown
        case #selector(goToHeading(_:)):
            return activeDocument != nil
        case #selector(showCommandPalette(_:)), #selector(goToLine(_:)), #selector(goToFile(_:)):
            return true
        case #selector(toggleSidebar(_:)):
            item.title = isSidebarVisible ? "Hide Sidebar" : "Show Sidebar"
            return folder != nil
        case #selector(closeFolder(_:)), #selector(showFindInFiles(_:)), #selector(newFileInFolder(_:)):
            return folder != nil
        case #selector(revealInFinder(_:)):
            return folder != nil || activeDocument?.url != nil
        case #selector(useSelectionForFind(_:)):
            return !(activeDocument?.buffer.selection.isEmpty ?? true)
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)):
            return tabs.count > 1
        case #selector(moveTabToNewWindow(_:)):
            return manager != nil && tabs.count > 1 && activeTab?.findResults == nil
        case #selector(setSyntax(_:)):
            item.state = activeDocument?.syntaxOverride == Self.syntaxOverride(tag: item.tag) ? .on : .off
            return activeDocument != nil
        case #selector(reopenWithEncoding(_:)):
            item.state = activeDocument?.encoding.encoding == TextEncoding.allCases[item.tag] ? .on : .off
            return activeDocument.map { $0.url != nil && !$0.isSaving } ?? false
        default:
            return true
        }
    }
}
