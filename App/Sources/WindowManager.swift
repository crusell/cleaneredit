import AppKit
import EditorCore
import SessionCore

/// Every editor window (PLAN 3.13). Owns the list in most-recently-focused order, routes opened files and folders
/// to the current window or a new one, finds a file already open in any window (one buffer per file), and moves
/// tabs between windows with their buffer as-is (unsaved text, undo, selections, scroll).
///
/// Shared by all windows: the Metal device, pipeline and glyph atlas (`Renderer.shared`), the shaped-line caches
/// (`LineShaper.shared`), fonts. Per window: its editor view's drawable, tab bar, folder, find bar, palette.
@MainActor
final class WindowManager {
    /// Front to back: the most recently focused first.
    private(set) var controllers: [MainWindowController] = []
    weak var session: SessionController?
    /// Called once, after a window first presents a frame (Sparkle starts then, PLAN 3.12).
    var onFirstFrame: ((CFTimeInterval) -> Void)?
    /// Tests: answers "replace or new window" instead of the alert.
    var folderChoice: ((MainWindowController, URL) -> FolderChoice)?

    enum FolderChoice { case replace, newWindow, cancel }

    /// The window commands go to: the focused one, else the most recently focused.
    var current: MainWindowController? { controllers.first }

    // MARK: Windows

    /// A new empty window: at `frame`, or cascaded from the current window. Nil when Metal is unavailable.
    @discardableResult
    func newWindow(frame: NSRect? = nil, show: Bool = true) -> MainWindowController? {
        guard let wc = MainWindowController.make() else {
            Perf.log.error("Metal unavailable")
            return nil
        }
        if onFirstFrame != nil {
            wc.editorView.onFirstPresent = { [weak self] t in
                guard let f = self?.onFirstFrame else { return }
                self?.onFirstFrame = nil
                f(t)
            }
        }
        if let frame {
            wc.window?.setFrame(frame, display: false)
        } else if let from = current?.window, let w = wc.window {
            // Below and right of the current window, like other document apps.
            let topLeft = NSPoint(x: from.frame.minX, y: from.frame.maxY)
            w.setFrameTopLeftPoint(w.cascadeTopLeft(from: w.cascadeTopLeft(from: topLeft)))
        }
        register(wc)
        if show { wc.showWindow(nil) }
        return wc
    }

    /// Adds `wc` to the windows (behind the current one in focus order until it becomes main).
    func register(_ wc: MainWindowController) {
        wc.manager = self
        wc.session = session
        wc.onClose = { [weak self, weak wc] in
            guard let self, let wc else { return }
            self.controllers.removeAll { $0 === wc }
            self.session?.noteChange()
            // A window can close mid-drag (its last tab dropped on another window): its tab bar is the drag
            // source, so the controller and its views live until the drag session has ended.
            DispatchQueue.main.async { withExtendedLifetime(wc) {} }
        }
        controllers.append(wc)
        session?.noteChange()
    }

    /// A window became main: it is now the current one.
    func noteMain(_ wc: MainWindowController) {
        guard controllers.first !== wc, let i = controllers.firstIndex(where: { $0 === wc }) else { return }
        controllers.insert(controllers.remove(at: i), at: 0)
        session?.noteChange()
    }

    /// Brings `wc` to the front and makes it the current window right away (not only once AppKit makes it main,
    /// which does not happen while the app is inactive).
    func focus(_ wc: MainWindowController) {
        if let w = wc.window, w.isMiniaturized { w.deminiaturize(nil) }
        wc.window?.makeKeyAndOrderFront(nil)
        noteMain(wc)
    }

    // MARK: Finding open files

    /// The window and tab index showing `url`, in any window (resolved paths compared).
    func locate(_ url: URL) -> (MainWindowController, Int)? {
        for wc in controllers { if let i = wc.index(of: url) { return (wc, i) } }
        return nil
    }

    func locate(tabID: String) -> (MainWindowController, Tab)? {
        for wc in controllers { if let t = wc.tabs.first(where: { $0.id == tabID }) { return (wc, t) } }
        return nil
    }

    /// The window whose folder is `url`.
    func window(withFolder url: URL) -> MainWindowController? {
        let path = FolderController.realPath(url)
        return controllers.first { $0.folder.map { FolderController.realPath($0.url) } == path }
    }

    /// Loaded documents of every window.
    var documents: [Document] { controllers.flatMap { $0.tabs.compactMap(\.document) } }

    /// `doc` changed outside its editor (Replace in files): every window showing it repaints.
    func textChanged(_ doc: Document) {
        for wc in controllers where wc.activeDocument === doc {
            wc.editorView.textChanged()
            wc.refresh()
        }
    }

    // MARK: Opening (PLAN 3.13)

    /// Opens `urls`. Folders: the first goes to the current window (asking "replace or new window" if it has
    /// another folder), each further one to a new window (one folder per window). Files go to the window that
    /// got the first folder, else the current one. `inNewWindow` (Open in New Window, Option held) starts with a new
    /// window instead. A file or folder already open in some window is focused there, never opened twice.
    /// `window` (a drop on it) takes the place of the current window.
    func open(_ urls: [URL], inNewWindow: Bool = false, in window: MainWindowController? = nil) {
        guard !urls.isEmpty else { return }
        let folders = urls.filter(\.isDirectory)
        let files = urls.filter { !$0.isDirectory }
        let current = window ?? self.current
        var target = inNewWindow ? nil : current
        var filesTarget: MainWindowController?
        for f in folders {
            if let w = self.window(withFolder: f) {
                NSDocumentController.shared.noteNewRecentDocumentURL(f)
                focus(w)
                if filesTarget == nil { filesTarget = w }
                continue
            }
            if let t = target {
                target = nil                    // the current window takes one folder at most
                let choice = t.folder == nil ? .replace : chooseFolderWindow(t, f)
                if choice == .cancel { continue }
                if choice == .replace {
                    NSDocumentController.shared.noteNewRecentDocumentURL(f)
                    t.openFolder(f)
                    focus(t)
                    if filesTarget == nil { filesTarget = t }
                    continue
                }
            }
            guard let w = newWindow() else { continue }
            NSDocumentController.shared.noteNewRecentDocumentURL(f)
            w.openFolder(f)
            focus(w)
            if filesTarget == nil { filesTarget = w }
        }
        guard !files.isEmpty else { return }
        // Only files open nowhere yet need a window; the others are shown where they are.
        if let wc = filesTarget ?? (inNewWindow ? nil : current) {
            wc.open(files)
        } else if files.contains(where: { locate($0) == nil }) {
            newWindow()?.open(files)
        } else if let (wc, i) = locate(files[files.count - 1]) {
            wc.activate(i)
            focus(wc)
        }
    }

    /// Opening a folder in a window that has one: replace it, or open a new window (PLAN 3.13).
    private func chooseFolderWindow(_ wc: MainWindowController, _ url: URL) -> FolderChoice {
        if let folderChoice { return folderChoice(wc, url) }
        let alert = NSAlert()
        alert.messageText = "Open “\(url.lastPathComponent)” in a new window?"
        alert.informativeText = "This window already shows the folder “\(wc.folder?.name ?? "")”. "
            + "You can open the new folder in its own window, or replace this window’s folder."
        alert.addButton(withTitle: "New Window")
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .newWindow
        case .alertSecondButtonReturn: return .replace
        default: return .cancel
        }
    }

    // MARK: Moving tabs (PLAN 3.13)

    /// Moves `tab` into `target` at `index` (or at the end) and activates it there. The buffer moves as-is.
    /// Results tabs stay in their window: they belong to its folder.
    @discardableResult
    func move(_ tab: Tab, to target: MainWindowController, at index: Int? = nil) -> Bool {
        guard tab.findResults == nil, let (source, _) = locate(tabID: tab.id) else { return false }
        if source === target {
            guard let from = source.tabs.firstIndex(where: { $0 === tab }) else { return false }
            // `index` is an insertion point in the bar, counted with the tab still in place.
            let to = index.map { $0 > from ? $0 - 1 : $0 } ?? source.tabs.count - 1
            source.moveTab(from: from, to: min(max(0, to), source.tabs.count - 1))
            return true
        }
        holdingCaptures {
            source.detach(tab)
            target.add(tab, activate: true, at: index)
        }
        focus(target)
        return true
    }

    /// Moves `tab` into a new window whose top-left corner is at `topLeft` (screen coordinates), or cascaded.
    @discardableResult
    func moveToNewWindow(_ tab: Tab, topLeft: NSPoint? = nil) -> MainWindowController? {
        guard tab.findResults == nil, let (source, _) = locate(tabID: tab.id) else { return nil }
        let size = source.window?.frame.size ?? NSSize(width: 1000, height: 720)
        let frame = topLeft.map { NSRect(x: $0.x, y: $0.y - size.height, width: size.width, height: size.height) }
        guard let wc = newWindow(frame: frame) else { return nil }
        wc.sidebarWidth = source.sidebarWidth
        holdingCaptures {
            source.detach(tab)
            wc.add(tab, activate: true)
        }
        focus(wc)
        return wc
    }

    /// Runs `body` with session captures held, then captures once: detaching activates another tab in the source
    /// window, which captures at once, and that generation would have the moved tab in no window.
    private func holdingCaptures(_ body: () -> Void) {
        let hold = session.map { !$0.isRestoring } ?? false
        if hold { session?.isRestoring = true }
        body()
        if hold { session?.isRestoring = false }
    }

    // MARK: Full screen (PLAN 3.13)

    /// Restored full-screen windows waiting their turn: AppKit runs one full-screen transition at a time.
    private var pendingFullScreen: [MainWindowController] = []
    private var enteringFullScreen = false

    /// Puts `wcs` in full screen, one window after another.
    func enterFullScreen(_ wcs: [MainWindowController]) {
        pendingFullScreen += wcs
        if !enteringFullScreen { nextFullScreen() }
    }

    /// A window finished (or failed) entering full screen: the next waiting one goes.
    func fullScreenTransitionEnded() {
        if enteringFullScreen { nextFullScreen() }
    }

    private func nextFullScreen() {
        enteringFullScreen = false
        while !pendingFullScreen.isEmpty {
            let wc = pendingFullScreen.removeFirst()
            guard let w = wc.window, w.isVisible, !wc.isFullScreen else { continue }
            enteringFullScreen = true
            w.toggleFullScreen(nil)
            return
        }
    }

    // MARK: Shared resources (PLAN 3.12)

    /// Memory pressure: drop the caches shared by all windows and each window's per-tab caches.
    func purgeCaches() {
        LineShaper.purgeAll()
        Renderer.shared?.atlas.purge()
        for wc in controllers {
            wc.editorView.purgeCaches()
            wc.dropInactiveHighlighting()
            wc.editorView.needsDisplay = true
        }
    }
}
