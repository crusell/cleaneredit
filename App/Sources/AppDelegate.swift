import AppKit
import EditorCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var windows: [EditorWindowController] = []
    private var bench: Bench?
    private var spikes: SpikeRunner?
    private var updater: Updater?
    private var memoryPressure: DispatchSourceMemoryPressure?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build(target: self)
        // Before files arrive, or it would delete the clones of files opened at launch.
        Document.cleanUpBuffers()
        // Created before files arrive: `application(_:open:)` runs before didFinishLaunching.
        switch LaunchMode.current {
        case .bench: bench = Bench(app: self)
        case .spikePrepare, .spikeResolve: spikes = SpikeRunner(mode: LaunchMode.current)
        case .normal: break
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchMemoryPressure()
        switch LaunchMode.current {
        case .bench: bench?.start()
        case .spikePrepare, .spikeResolve: spikes?.start()
        case .normal:
            if windows.isEmpty { openUntitled() }
        }
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        switch LaunchMode.current {
        case .bench: bench?.enqueue(urls)
        case .spikePrepare, .spikeResolve: spikes?.received(urls)
        case .normal: for url in urls { open(url) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: Windows

    @discardableResult
    func openUntitled(onFirstPresent: ((CFTimeInterval) -> Void)? = nil) -> EditorWindowController? {
        show(Document(), onFirstPresent: onFirstPresent)
    }

    @discardableResult
    func open(_ url: URL, onFirstPresent: ((CFTimeInterval) -> Void)? = nil) -> EditorWindowController? {
        if let existing = windows.first(where: { $0.doc.url == url }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        do {
            let doc = try Document(url: url)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            return show(doc, onFirstPresent: onFirstPresent)
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    private func show(_ doc: Document, onFirstPresent: ((CFTimeInterval) -> Void)?) -> EditorWindowController? {
        guard let wc = EditorWindowController(document: doc) else {
            Perf.log.error("Metal unavailable")
            return nil
        }
        let isFirst = windows.isEmpty
        wc.editorView.onFirstPresent = { [weak self] t in
            onFirstPresent?(t)
            if isFirst { self?.afterFirstFrame() }
        }
        wc.onClose = { [weak self, weak wc] in self?.windows.removeAll { $0 === wc } }
        windows.append(wc)
        wc.showWindow(nil)
        return wc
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
        for url in panel.urls { open(url) }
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
        for wc in windows { wc.editorView.purgeCaches() }
        Renderer.shared?.atlas.purge()
        for wc in windows { wc.editorView.needsDisplay = true }
    }
}

@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    let doc: Document
    let editorView: EditorView
    var onClose: (() -> Void)?

    init?(document: Document) {
        guard let view = EditorView(document: document) else { return nil }
        doc = document
        editorView = view
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = document.displayName
        if let url = document.url { window.representedURL = url }
        // System window tabs until the custom tab bar (Phase 1).
        window.tabbingMode = .preferred
        window.contentView = view
        window.initialFirstResponder = view
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { onClose?() }
}
