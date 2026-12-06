import AppKit
import EditorCore
import SessionCore

/// A tab: a document, or only its URL (or session record) until first activated (PLAN 3.10, 3.12: lazy loading).
@MainActor
final class Tab {
    /// Stable across sessions; names the tab's snapshot files.
    let id: String
    private(set) var document: Document?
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
    }

    init(url: URL) {
        id = UUID().uuidString
        document = nil
        pendingURL = url
        store = nil
    }

    /// A tab from the session manifest; `store` locates its snapshot.
    init(record r: TabRecord, store: SessionStore) {
        id = r.id
        record = r
        pendingURL = r.path.map { URL(fileURLWithPath: $0) }
        self.store = store
        viewState = EditorView.ViewState(anchor: r.scrollAnchor, yOffset: r.scrollY, scrollX: r.scrollX)
        if let b = r.bookmark, let p = r.path { bookmark = (p, b) }
        // A restored buffer starts at version 0, so this snapshot stays valid until the first edit.
        if r.snapshot != nil || r.journal != nil {
            snapshot = SnapshotRef(name: r.snapshot, journal: r.journal, length: r.snapshotLength ?? r.journal?.length ?? 0,
                                   version: 0)
        }
    }

    var url: URL? { document?.url ?? pendingURL }
    var title: String { document?.displayName ?? pendingURL?.lastPathComponent ?? "Untitled" }
    var isDirty: Bool { document?.isDirty ?? record?.isDirty ?? false }
    var isLoaded: Bool { document != nil }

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
            d = try Document(url: pendingURL!)
        }
        document = d
        return d
    }

    /// Closes the document and retires the session's large-tier copies of its buffers.
    func close() {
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

/// The one window (PLAN 3.10): custom tab bar, optional find bar, one editor view shared by all tabs, status bar.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private(set) var tabs: [Tab] = []
    private(set) var activeIndex: Int?
    let editorView: EditorView
    private let tabBar = TabBarView()
    private let statusBar = StatusBarView()
    let findBar = FindBar()
    private(set) var isFindBarVisible = false
    /// Shown while no tab is active.
    private let placeholder: Document
    private var findTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    private var recountWork: DispatchWorkItem?
    private var countedVersion = -1
    var onClose: (() -> Void)?
    /// Hot exit (PLAN 5): told about every change to tabs, text, selection, scroll and the window frame.
    weak var session: SessionController?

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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 400, height: 240)
        let content = ContentView()
        window.contentView = content
        super.init(window: window)
        content.controller = self
        for v in [tabBar, findBar, editorView, statusBar] as [NSView] { content.addSubview(v) }
        findBar.isHidden = true
        window.initialFirstResponder = editorView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("MainWindow")

        tabBar.onSelect = { [weak self] i in self?.activate(i) }
        tabBar.onClose = { [weak self] i in self?.closeTab(at: i) }
        tabBar.onMove = { [weak self] from, to in self?.moveTab(from: from, to: to) }
        editorView.onStateChange = { [weak self] in self?.editorStateChanged() }
        editorView.onViewportChange = { [weak self] in self?.session?.noteChange() }
        findBar.onChange = { [weak self] in self?.searchChanged() }
        findBar.onFind = { [weak self] forward in self?.find(forward: forward) }
        findBar.onClose = { [weak self] in self?.closeFindBar(nil) }
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private final class ContentView: NSView {
        weak var controller: MainWindowController?
        override func layout() {
            super.layout()
            controller?.layoutContent(bounds)
        }
    }

    fileprivate func layoutContent(_ b: NSRect) {
        var top = b.maxY
        tabBar.frame = NSRect(x: 0, y: top - TabBarView.height, width: b.width, height: TabBarView.height)
        top -= TabBarView.height
        if isFindBarVisible {
            findBar.frame = NSRect(x: 0, y: top - FindBar.height, width: b.width, height: FindBar.height)
            top -= FindBar.height
        }
        statusBar.frame = NSRect(x: 0, y: 0, width: b.width, height: StatusBarView.height)
        editorView.frame = NSRect(x: 0, y: StatusBarView.height, width: b.width, height: max(0, top - StatusBarView.height))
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

    private func prepare(_ doc: Document, _ tab: Tab) {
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
        if let a = activeIndex, a != i, tabs.indices.contains(a) { tabs[a].viewState = editorView.viewState }
        let tab = tabs[i]
        let wasLoaded = tab.isLoaded
        let doc: Document
        do {
            doc = try tab.load()
        } catch {
            tabs.remove(at: i)
            if let a = activeIndex, a >= i { activeIndex = tabs.isEmpty ? nil : max(0, a - 1) }
            presentError(error)
            if tabs.isEmpty { window?.close() } else if activeIndex == nil { activate(min(i, tabs.count - 1)) } else { refresh() }
            return
        }
        if !wasLoaded { prepare(doc, tab) }
        activeIndex = i
        editorView.setDocument(doc, state: tab.viewState)
        if isFindBarVisible { updateSearch() } else { editorView.findHighlight = nil }
        refresh()
        if window?.firstResponder !== findBar.field.currentEditor() { window?.makeFirstResponder(editorView) }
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
            activeIndex = nil
            editorView.setDocument(placeholder, state: .init())
            window?.close()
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

    func windowDidMove(_ notification: Notification) { session?.noteChange() }
    func windowDidResize(_ notification: Notification) { session?.noteChange() }

    /// The active tab's scroll position lives in the editor view; copy it to the tab (session capture, tab switch).
    func storeActiveViewState() {
        if let a = activeIndex, tabs.indices.contains(a) { tabs[a].viewState = editorView.viewState }
    }

    func windowWillClose(_ notification: Notification) {
        for tab in tabs { tab.close() }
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
        if isFindBarVisible, let doc = activeDocument, doc.buffer.version != countedVersion { scheduleRecount() }
    }

    /// Updates tab bar, window title and status bar from the active document.
    func refresh() {
        tabBar.items = tabs.map { .init(title: $0.title, isDirty: $0.isDirty, toolTip: $0.url?.path) }
        tabBar.activeIndex = activeIndex
        guard let window else { return }
        let doc = activeDocument
        window.title = activeTab?.title ?? "CleanerEdit"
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
        if doc.isSourceDamaged { parts.append("File truncated by another app — can’t save") }
        if doc.isReadOnly { parts.append("Read-only") }
        if doc.isMissingOnDisk { parts.append("Deleted on disk") }
        if doc.hasExternalConflict { parts.append("Changed on disk") }
        if doc.isLarge { parts.append(doc.isUncloned ? "Large file (not cloned)" : "Large file") }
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

    // MARK: Find (PLAN 3.8, literal)

    var currentSearch: LiteralSearch? {
        let s = findBar.field.stringValue
        return s.isEmpty ? nil : LiteralSearch(s, caseSensitive: findBar.caseSensitive)
    }

    @objc func showFindBar(_ sender: Any?) {
        if let doc = activeDocument {
            let r = doc.buffer.selection.range
            if !r.isEmpty, r.count < 1000 {
                let bytes = doc.tree.copyBytes(r)
                if !bytes.contains(10) { findBar.field.stringValue = String(decoding: bytes, as: UTF8.self) }
            }
        }
        setFindBarVisible(true)
        window?.makeFirstResponder(findBar.field)
        findBar.field.selectText(nil)
        updateSearch()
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
        findBar.field.stringValue = String(decoding: doc.tree.copyBytes(doc.buffer.selection.range), as: UTF8.self)
        if isFindBarVisible { updateSearch() }
    }

    private func setFindBarVisible(_ visible: Bool) {
        isFindBarVisible = visible
        findBar.isHidden = !visible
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

    /// Searches off the main thread on the current snapshot; the result is applied only if the text and tab are
    /// unchanged (PLAN 3.12: no work proportional to file size on the main thread).
    func find(forward: Bool, incremental: Bool = false) {
        guard let search = currentSearch, let doc = activeDocument else { return }
        let tree = doc.tree, version = doc.buffer.version, sel = doc.buffer.selection.range
        let from = incremental || !forward ? sel.lowerBound : sel.upperBound
        findTask?.cancel()
        findTask = Task.detached(priority: .userInitiated) { [weak self] in
            let r = forward ? search.next(in: tree, from: from) : search.previous(in: tree, before: from)
            await MainActor.run {
                guard let self, !Task.isCancelled, doc === self.activeDocument, doc.buffer.version == version else { return }
                guard let r else {
                    if !incremental { NSSound.beep() }
                    return
                }
                doc.buffer.selection = Selection(anchor: r.lowerBound, head: r.upperBound)
                self.editorView.selectionChanged()
            }
        }
    }

    private func scheduleRecount() {
        recountWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.recount() } }
        recountWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Counts all matches in the background (cancelable); the label shows the result.
    private func recount() {
        countTask?.cancel()
        guard let search = currentSearch, let doc = activeDocument else {
            findBar.countLabel.stringValue = ""
            return
        }
        let tree = doc.tree
        countedVersion = doc.buffer.version
        findBar.countLabel.stringValue = "…"
        countTask = Task.detached(priority: .utility) { [weak self] in
            let n = search.count(in: tree, isCancelled: { Task.isCancelled })
            await MainActor.run {
                guard let self, let n, !Task.isCancelled else { return }
                self.findBar.countLabel.stringValue = n == 0 ? "Not found" : n == 1 ? "1 match" : "\(n) matches"
            }
        }
    }

    // MARK: Validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(saveDocument(_:)), #selector(saveDocumentAs(_:)):
            return activeDocument.map { !$0.isSaving && $0.loadProgress == nil } ?? false
        case #selector(closeTab(_:)), #selector(showFindBar(_:)):
            return activeDocument != nil
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return activeDocument != nil && currentSearch != nil
        case #selector(useSelectionForFind(_:)):
            return !(activeDocument?.buffer.selection.isEmpty ?? true)
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)):
            return tabs.count > 1
        case #selector(reopenWithEncoding(_:)):
            item.state = activeDocument?.encoding.encoding == TextEncoding.allCases[item.tag] ? .on : .off
            return activeDocument.map { $0.url != nil && !$0.isSaving } ?? false
        default:
            return true
        }
    }
}
