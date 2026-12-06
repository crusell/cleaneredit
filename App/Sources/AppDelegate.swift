import AppKit
import EditorCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var mainWindow: MainWindowController?
    private var bench: Bench?
    private var spikes: SpikeRunner?
    private var saveSpike: SaveSpike?
    private var updater: Updater?
    private var memoryPressure: DispatchSourceMemoryPressure?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The first NSDocumentController created becomes the shared one; ours routes Open Recent to tabs.
        _ = DocumentController()
        NSApp.mainMenu = MainMenu.build(target: self)
        // Before files arrive, or it would delete the clones of files opened at launch.
        Document.cleanUpBuffers()
        // Created before files arrive: `application(_:open:)` runs before didFinishLaunching.
        switch LaunchMode.current {
        case .bench: bench = Bench(app: self)
        case .spikePrepare, .spikeResolve: spikes = SpikeRunner(mode: LaunchMode.current)
        case .spikeSave: saveSpike = SaveSpike()
        case .normal: break
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchMemoryPressure()
        switch LaunchMode.current {
        case .bench: bench?.start()
        case .spikePrepare, .spikeResolve: spikes?.start()
        case .spikeSave: saveSpike?.start()
        case .normal:
            if mainWindow == nil { openUntitled() }
        }
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        switch LaunchMode.current {
        case .bench: bench?.enqueue(urls)
        case .spikePrepare, .spikeResolve: spikes?.received(urls)
        case .spikeSave: saveSpike?.received(urls)
        case .normal: open(urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindow == nil { openUntitled() }
        return true
    }

    /// No hot exit yet (Phase 2): unsaved changes are asked about before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        (mainWindow?.confirmCloseAll() ?? true) ? .terminateNow : .terminateCancel
    }

    // MARK: Window and tabs

    /// The one window, created on demand.
    private func ensureWindow() -> MainWindowController? {
        if let mainWindow { return mainWindow }
        guard let wc = MainWindowController.make() else {
            Perf.log.error("Metal unavailable")
            return nil
        }
        wc.editorView.onFirstPresent = { [weak self] _ in self?.afterFirstFrame() }
        wc.onClose = { [weak self, weak wc] in if self?.mainWindow === wc { self?.mainWindow = nil } }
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

    /// Opens `urls` as tabs. Only the last one is loaded now; the others load when first activated (PLAN 3.10).
    func open(_ urls: [URL]) {
        guard let wc = ensureWindow(), !urls.isEmpty else { return }
        var last: Int?
        var insertAt: Int?          // keep the order of `urls`; each new tab goes after the previous one
        for url in urls {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            if let i = wc.index(of: url) { last = i; continue }
            wc.add(Tab(url: url), activate: false, at: insertAt)
            last = wc.index(of: url)
            insertAt = last.map { $0 + 1 }
        }
        if let last { wc.activate(last) }
        wc.window?.makeKeyAndOrderFront(nil)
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
        panel.canChooseDirectories = false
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
