import AppKit
import EditorCore
import SessionCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var mainWindow: MainWindowController?
    private var bench: Bench?
    private var spikes: SpikeRunner?
    private var saveSpike: SaveSpike?
    private var updater: Updater?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private(set) var session: SessionController?
    private var harness: HotExitHarness?
    private var probe: TruncationProbe?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The first NSDocumentController created becomes the shared one; ours routes Open Recent to tabs.
        _ = DocumentController()
        NSApp.mainMenu = MainMenu.build(target: self)
        if LaunchMode.current == .hotExitDrive, CommandLine.arguments.contains("--session-reset"), let root = SessionPaths.root {
            try? FileManager.default.removeItem(at: root)
        }
        // Before files arrive, or it would delete the clones of files opened at launch. With a session, loading it
        // does this and keeps the files its large-tier journals need.
        if !LaunchMode.current.usesSession { Document.cleanUpBuffers() }
        // Created before files arrive: `application(_:open:)` runs before didFinishLaunching.
        switch LaunchMode.current {
        case .bench: bench = Bench(app: self)
        case .spikePrepare, .spikeResolve: spikes = SpikeRunner(mode: LaunchMode.current)
        case .spikeSave: saveSpike = SaveSpike()
        case .hotExitDrive, .hotExitVerify: harness = HotExitHarness(app: self)
        case .truncateProbe: probe = TruncationProbe(app: self)
        case .normal: break
        }
        // The session is read before anything else (PLAN 3.12) and before files from the launch event arrive,
        // which then open after the restored tabs.
        if LaunchMode.current.usesSession { restoreSession() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchMemoryPressure()
        switch LaunchMode.current {
        case .bench: bench?.start()
        case .spikePrepare, .spikeResolve: spikes?.start()
        case .spikeSave: saveSpike?.start()
        case .truncateProbe: break
        case .normal, .hotExitDrive, .hotExitVerify:
            if mainWindow == nil { openUntitled() }
            harness?.start()
        }
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        switch LaunchMode.current {
        case .bench: bench?.enqueue(urls)
        case .spikePrepare, .spikeResolve: spikes?.received(urls)
        case .spikeSave: saveSpike?.received(urls)
        case .truncateProbe: probe?.received(urls)
        case .normal, .hotExitVerify: open(urls)
        case .hotExitDrive:
            open(urls)
            harness?.received(urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindow == nil { openUntitled() }
        return true
    }

    /// Hot exit: quitting never asks; the session (with unsaved text) is written synchronously (PLAN 5).
    /// Without a session (measurement runs, hosted tests), or if it could not be written, unsaved changes are
    /// asked about as before.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let session, session.flush(wait: true) { return .terminateNow }
        return (mainWindow?.confirmCloseAll() ?? true) ? .terminateNow : .terminateCancel
    }

    // MARK: Session (PLAN 5)

    private func restoreSession() {
        guard let root = SessionPaths.root else { return }
        let store: SessionStore
        do { store = try SessionStore(directory: root) } catch {
            Perf.log.error("session directory unavailable: \(String(describing: error))")
            return
        }
        let session = SessionController(store: store)
        self.session = session
        let loaded = session.load()
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.session?.flush() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.session?.flush(wait: true) }
        }
        guard let m = loaded?.manifest else { return }
        let folderURL = m.folderBookmark.flatMap(Self.resolveFolder)
        guard !m.tabs.isEmpty || folderURL != nil else { return }
        guard let wc = ensureWindow(frame: m.windowFrame.map(NSRectFromString)) else { return }
        if let width = m.sidebarWidth { wc.sidebarWidth = CGFloat(width) }
        if let (url, bookmark) = folderURL {
            wc.openFolder(url, bookmark: bookmark)
            if m.sidebarHidden == true { wc.setSidebarVisible(false) }
        }
        for r in m.tabs { wc.add(Tab(record: r, store: store), activate: false) }
        if !wc.tabs.isEmpty { wc.activate(min(max(0, m.activeTab ?? 0), wc.tabs.count - 1)) }
    }

    /// The folder of a session bookmark, and the bookmark to keep (refreshed if stale). Nil if it is gone.
    static func resolveFolder(_ data: Data) -> (URL, Data)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        var isDir: ObjCBool = false
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let fresh = stale ? (try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)) : nil
        return (url, fresh ?? data)
    }

    /// Recover… : orphaned snapshots (text a crash left without a manifest entry) open as Untitled tabs.
    @objc func recoverUnsavedBuffers(_ sender: Any?) {
        guard let session else { return }
        let orphans = session.store.orphans()
        guard !orphans.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = orphans.count == 1 ? "Recover 1 unsaved buffer?" : "Recover \(orphans.count) unsaved buffers?"
        alert.informativeText = "This text is from earlier sessions that ended before it was recorded. "
            + "Each buffer opens as an Untitled tab. Unrecovered buffers are deleted after 7 days."
        alert.addButton(withTitle: "Recover")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        recover(orphans)
    }

    /// Opens `orphans` as Untitled tabs and removes them once the session holds their text.
    func recover(_ orphans: [URL]) {
        guard let session, let wc = ensureWindow() else { return }
        var recovered: [URL] = []
        for url in orphans {
            guard let text = try? DocumentIO.loadSnapshot(path: url.path) else { continue }
            wc.add(Tab(document: Document(untitled: text.tree)), activate: true, at: wc.tabs.count)
            recovered.append(url)
        }
        guard session.flush(wait: true) else { return }
        session.store.removeOrphans(recovered)
    }

    var canRecover: Bool { session?.hasOrphans ?? false }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(recoverUnsavedBuffers(_:)) ? canRecover : true
    }

    // MARK: Window and tabs

    /// The one window, created on demand (at `frame` when restoring a session).
    private func ensureWindow(frame: NSRect? = nil) -> MainWindowController? {
        if let mainWindow { return mainWindow }
        guard let wc = MainWindowController.make() else {
            Perf.log.error("Metal unavailable")
            return nil
        }
        wc.editorView.onFirstPresent = { [weak self] _ in self?.afterFirstFrame() }
        wc.onClose = { [weak self, weak wc] in if self?.mainWindow === wc { self?.mainWindow = nil } }
        // Only on a connected screen: a frame from a display that is gone would put the window off screen.
        if let frame, frame.width > 0, frame.height > 0, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            wc.window?.setFrame(frame, display: false)
        }
        wc.session = session
        session?.window = wc
        mainWindow = wc
        wc.showWindow(nil)
        return wc
    }

    @discardableResult
    func openUntitled(onFirstPresent: (@MainActor (CFTimeInterval) -> Void)? = nil) -> Tab? {
        guard let wc = ensureWindow() else { return nil }
        let tab = Tab(document: Document())
        wc.add(tab, activate: true)
        if let onFirstPresent { wc.editorView.onFirstPresent = onFirstPresent }
        return tab
    }

    /// Opens `urls`: folders become the window's folder (the last one wins: one folder per window, PLAN 3.11),
    /// files open as tabs. Only the last file is loaded now; the others load when first activated (PLAN 3.10).
    func open(_ urls: [URL]) {
        guard !urls.isEmpty, let wc = ensureWindow() else { return }
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if let f = folders.last { wc.openFolder(f) }
        wc.open(urls.filter { u in !folders.contains(u) })
        wc.window?.makeKeyAndOrderFront(nil)
    }

    @objc func openFolderPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        open([url])
    }

    /// Opens one file and activates it; nil if it could not be loaded.
    @discardableResult
    func open(_ url: URL, onFirstPresent: (@MainActor (CFTimeInterval) -> Void)?) -> Tab? {
        open([url])
        guard let wc = mainWindow, let tab = wc.activeTab, tab.isLoaded, wc.index(of: url) == wc.activeIndex else { return nil }
        if let onFirstPresent { wc.editorView.onFirstPresent = onFirstPresent }
        return tab
    }

    /// Sparkle is loaded after the first frame (PLAN 3.12 Startup), and only once a feed is configured.
    private func afterFirstFrame() {
        guard LaunchMode.current == .normal, updater == nil else { return }
        updater = Updater.startIfConfigured()
        if updater != nil { NSApp.mainMenu = MainMenu.build(target: self) }
    }

    var canCheckForUpdates: Bool { updater != nil }

    // MARK: Actions

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        open(panel.urls)
    }

    @objc func newDocument(_ sender: Any?) { openUntitled() }

    @objc func checkForUpdates(_ sender: Any?) { updater?.checkForUpdates() }

    // MARK: Memory pressure (PLAN 3.12)

    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.purgeCaches() }
        }
        source.resume()
        memoryPressure = source
    }

    func purgeCaches() {
        mainWindow?.editorView.purgeCaches()
        Renderer.shared?.atlas.purge()
        mainWindow?.editorView.needsDisplay = true
    }
}


/// Routes Open Recent to tabs. There is no NSDocument subclass (PLAN 3.10); AppKit still keeps the recent list
/// (with sandbox bookmarks) through `noteNewRecentDocumentURL`.
@MainActor
final class DocumentController: NSDocumentController {
    override func openDocument(withContentsOf url: URL, display displayDocument: Bool,
                               completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
        (NSApp.delegate as? AppDelegate)?.open([url])
        completionHandler(nil, false, nil)
    }
}
