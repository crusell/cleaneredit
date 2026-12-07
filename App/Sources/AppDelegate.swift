import AppKit
import EditorCore
import SessionCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Every window (PLAN 3.13).
    let windows = WindowManager()
    /// The window commands and opened files go to.
    var currentWindow: MainWindowController? { windows.current }
    private var bench: Bench?
    private var spikes: SpikeRunner?
    private var saveSpike: SaveSpike?
    private var updater: Updater?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private(set) var session: SessionController?
    private var harness: HotExitHarness?
    private var probe: TruncationProbe?

    func applicationWillFinishLaunching(_ notification: Notification) {
        windows.onFirstFrame = { [weak self] t in self?.afterFirstFrame(t) }
        // Services › Open in CleanerEdit (Info.plist NSServices); set now so a service call that launches the app
        // finds its handler.
        if LaunchMode.current == .normal { NSApp.servicesProvider = self }
        // The first NSDocumentController created becomes the shared one; ours routes Open Recent to tabs.
        _ = DocumentController()
        NSApp.mainMenu = MainMenu.build(target: self)
        // Only a named session (harness, bench) can be reset; never the user's.
        if LaunchMode.current.usesSession, LaunchMode.value(of: "--session-name") != nil,
           CommandLine.arguments.contains("--session-reset"), let root = SessionPaths.root {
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
            if currentWindow == nil { openUntitled() }
            harness?.start()
        }
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        switch LaunchMode.current {
        case .bench: bench?.enqueue(urls)
        case .spikePrepare, .spikeResolve: spikes?.received(urls)
        case .spikeSave: saveSpike?.received(urls)
        case .truncateProbe: probe?.received(urls)
        // Finder drops and "Open With": a new window per the setting, Option held does the opposite (PLAN 3.13).
        case .normal, .hotExitVerify: open(urls, inNewWindow: Preferences.opensInNewWindowNow)
        case .hotExitDrive:
            open(urls)
            harness?.received(urls)
        }
    }

    /// Services › Open in CleanerEdit: the selected files and folders, opened as from Finder's Open With.
    @objc func openFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "No files to open." as NSString
            return
        }
        open(urls, inNewWindow: Preferences.opensInNewWindowNow)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if currentWindow == nil { openUntitled() }
        return true
    }

    /// Hot exit: quitting never asks; the session (with unsaved text) is written synchronously (PLAN 5).
    /// Without a session (measurement runs, hosted tests), or if it could not be written, unsaved changes are
    /// asked about as before.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let session, session.flush(wait: true) { return .terminateNow }
        for wc in windows.controllers where !wc.confirmCloseAll() { return .terminateCancel }
        return .terminateNow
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
        session.windows = windows
        windows.session = session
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
        Self.restore(m.windows, into: windows, store: store)
    }

    /// Recreates the session's windows (PLAN 3.13): back to front, so the frontmost is made last and ends up key.
    /// Each gets its frame (on its screen), folder, tabs and active tab, and full screen; only each window's active
    /// tab is loaded (PLAN 3.12). A window with neither tabs nor a folder that still opens is skipped.
    static func restore(_ records: [WindowRecord], into manager: WindowManager, store: SessionStore) {
        manager.session?.isRestoring = true
        defer { manager.session?.isRestoring = false }
        let screens = NSScreen.screens.compactMap { s in s.displayID.map { (id: $0, frame: s.visibleFrame) } }
        var fullScreen: [MainWindowController] = []
        for w in records.reversed() {
            let folderURL = w.folderBookmark.flatMap(resolveFolder)
            guard !w.tabs.isEmpty || folderURL != nil else { continue }
            let frame = w.frame.map(NSRectFromString).flatMap { WindowPlacement.frame($0, on: w.screen, screens: screens) }
            guard let wc = manager.newWindow(frame: frame) else { return }
            if let width = w.sidebarWidth { wc.sidebarWidth = CGFloat(width) }
            if let (url, bookmark) = folderURL {
                wc.openFolder(url, bookmark: bookmark)
                if w.sidebarHidden == true { wc.setSidebarVisible(false) }
            }
            for r in w.tabs { wc.add(Tab(record: r, store: store), activate: false) }
            if !wc.tabs.isEmpty { wc.activate(min(max(0, w.activeTab ?? 0), wc.tabs.count - 1)) }
            manager.focus(wc)
            if w.isFullScreen { fullScreen.append(wc) }
        }
        // After every window is placed: each goes to its own full-screen space.
        manager.enterFullScreen(fullScreen)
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
        guard let session, let wc = currentWindow ?? windows.newWindow() else { return }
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

    // MARK: Windows and tabs (PLAN 3.13)

    @discardableResult
    func openUntitled(onFirstPresent: (@MainActor (CFTimeInterval) -> Void)? = nil) -> Tab? {
        guard let wc = currentWindow ?? windows.newWindow() else { return nil }
        let tab = Tab(document: Document())
        wc.add(tab, activate: true)
        if let onFirstPresent { wc.editorView.onFirstPresent = onFirstPresent }
        return tab
    }

    /// File › New Window (⇧⌘N): a new window with an Untitled tab.
    @objc func newWindow(_ sender: Any?) {
        guard let wc = windows.newWindow() else { return }
        wc.add(Tab(document: Document()), activate: true)
        windows.focus(wc)
    }

    /// Opens `urls` (PLAN 3.11, 3.13): folders and files go to the current window, or a new one with `inNewWindow`;
    /// see `WindowManager.open`. Only the last file is loaded now; the others load when first activated (PLAN 3.10).
    func open(_ urls: [URL], inNewWindow: Bool = false) {
        windows.open(urls, inNewWindow: inNewWindow)
    }

    @objc func openFolderPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open([url], inNewWindow: Preferences.opensInNewWindowNow)
    }

    /// Opens one file and activates it; nil if it could not be loaded.
    @discardableResult
    func open(_ url: URL, onFirstPresent: (@MainActor (CFTimeInterval) -> Void)?) -> Tab? {
        open([url])
        guard let wc = currentWindow, let tab = wc.activeTab, tab.isLoaded, wc.index(of: url) == wc.activeIndex else { return nil }
        if let onFirstPresent { wc.editorView.onFirstPresent = onFirstPresent }
        return tab
    }

    /// When the first window first presented a frame (CACurrentMediaTime clock); the restore bench reads it.
    private(set) var firstFrameTime: CFTimeInterval?

    /// Sparkle is loaded after the first frame (PLAN 3.12 Startup), and only once a feed is configured.
    private func afterFirstFrame(_ t: CFTimeInterval) {
        firstFrameTime = t
        guard LaunchMode.current == .normal, updater == nil else { return }
        updater = Updater.startIfConfigured()
        if updater != nil { NSApp.mainMenu = MainMenu.build(target: self) }
    }

    var canCheckForUpdates: Bool { updater != nil }

    // MARK: Actions

    /// Open… (⌘O) into the current window, or a new one per the setting; Option held when confirming does the
    /// opposite (PLAN 3.13).
    @objc func openDocument(_ sender: Any?) { runOpenPanel(inNewWindow: false) }

    /// Open in New Window… (⌥⌘O).
    @objc func openDocumentInNewWindow(_ sender: Any?) { runOpenPanel(inNewWindow: true) }

    private func runOpenPanel(inNewWindow: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        open(panel.urls, inNewWindow: inNewWindow || Preferences.opensInNewWindowNow)
    }

    @objc func newDocument(_ sender: Any?) { openUntitled() }

    @objc func checkForUpdates(_ sender: Any?) { updater?.checkForUpdates() }

    // MARK: Settings (PLAN 9)

    private(set) var settings: SettingsWindowController?

    /// Settings… (⌘,): built on first use, released when closed.
    @objc func showSettings(_ sender: Any?) {
        if settings == nil {
            let updates = updater.map { u in
                SettingsWindowController.UpdateSetting(get: { u.automaticallyChecks }, set: { u.automaticallyChecks = $0 })
            }
            let wc = SettingsWindowController(updates: updates)
            wc.onClose = { [weak self] in DispatchQueue.main.async { self?.settings = nil } }
            settings = wc
        }
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Memory pressure (PLAN 3.12)

    private func watchMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.purgeCaches() }
        }
        source.resume()
        memoryPressure = source
    }

    /// Drops every cache, then hands the freed malloc pages back to the system: without that, memory freed by
    /// dropped syntax trees stays dirty in malloc's regions and still counts toward the footprint.
    func purgeCaches() {
        windows.purgeCaches()
        malloc_zone_pressure_relief(nil, 0)
    }
}


/// Routes Open Recent to tabs. There is no NSDocument subclass (PLAN 3.10); AppKit still keeps the recent list
/// (with sandbox bookmarks) through `noteNewRecentDocumentURL`.
@MainActor
final class DocumentController: NSDocumentController {
    override func openDocument(withContentsOf url: URL, display displayDocument: Bool,
                               completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
        (NSApp.delegate as? AppDelegate)?.open([url], inNewWindow: Preferences.opensInNewWindowNow)
        completionHandler(nil, false, nil)
    }
}

extension NSScreen {
    /// The display's `CGDirectDisplayID`.
    var displayID: UInt32? { (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }
}
