import AppKit
import EditorCore
import SessionCore

/// Hot-exit harness (PLAN 8 Phase 2 exit criterion), driven by scripts/hotexit-harness.sh. JSON lines on stdout.
///
/// `--hotexit-drive --seed N --files K`: the script opens K files by Apple Event (sandbox grants, as from Finder);
/// the driver adds 6 Untitled tabs, then edits, moves the caret, scrolls and switches tabs at random through the
/// editor's own commands, logging every tab's state (text hash, selection, scroll) after each step, until the
/// script kills the process with SIGKILL.
/// `--hotexit-verify`: a normal launch restores the session; the harness reports every tab's state, then saves
/// every dirty file tab through its restored bookmark (no panel) and quits.
@MainActor
final class HotExitHarness {
    private unowned let app: AppDelegate
    private let expectedFiles = Int(LaunchMode.value(of: "--files") ?? "") ?? 14
    private let untitledCount = 6
    private var rng: SplitMix64
    /// One run in four types without pauses or tab switches, so the 10 s maximum delay is what bounds the loss.
    private let continuous: Bool
    private var ready = false

    init(app: AppDelegate) {
        self.app = app
        let seed = UInt64(LaunchMode.value(of: "--seed") ?? "") ?? 1
        rng = SplitMix64(seed: seed)
        continuous = seed % 4 == 0
    }

    func start() {
        // Negative control for the harness itself: a longer debounce must make runs fail.
        if let d = LaunchMode.value(of: "--debounce").flatMap(Double.init) { app.session?.debounce = d }
        app.session?.onCommit = { gen, mainMs, writeMs, snapshots, ok in
            Report.emit("commit", ["gen": gen, "mainMs": mainMs, "writeMs": writeMs, "snapshots": snapshots, "ok": ok,
                                   "t": Date().timeIntervalSince1970])
        }
        if LaunchMode.current == .hotExitVerify {
            DispatchQueue.main.async { self.verify() }
        } else {
            Report.emit("launched", ["pid": Int(getpid()), "continuous": continuous])
        }
    }

    // MARK: Drive

    func received(_ urls: [URL]) {
        guard !ready, let wc = app.mainWindow, wc.tabs.filter({ $0.url != nil }).count >= expectedFiles else { return }
        ready = true
        for k in 0..<untitledCount {
            wc.add(Tab(document: Document()), activate: false, at: min(wc.tabs.count, k * 3 + 1))
        }
        // The 20-tab layout is on disk before editing starts, so every kill can expect all of it.
        app.session?.flush(wait: true)
        let layout: [[String: Any]] = wc.tabs.map { t in
            t.url.map { ["kind": "file", "path": $0.resolvingSymlinksInPath().path] } ?? ["kind": "untitled"]
        }
        Report.emit("ready", ["tabs": layout, "active": wc.activeIndex ?? -1, "t": Date().timeIntervalSince1970])
        logState()
        schedule(after: 0.05)
    }

    private func schedule(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.step() }
    }

    private func random(_ n: Int) -> Int { Int(rng.next() % UInt64(n)) }

    private func step() {
        guard let wc = app.mainWindow, let doc = wc.activeDocument else { return }
        let view = wc.editorView
        let r = random(100)
        if !continuous && r < 4 {
            schedule(after: 1.2 + Double(random(1300)) / 1000)     // a pause longer than the debounce interval
            return
        }
        if !continuous && r < 16 {
            wc.activate(random(wc.tabs.count))
        } else if r < 60 {
            let pool = doc.encoding.encoding == .utf8
                ? ["a", "b", "c", " ", "x", "yz", "é", "日本", "😀", "hello ", "\t", "ß"]
                : ["a", "b", " ", "é", "q", "Z"]
            view.insertText(pool[random(pool.count)], replacementRange: NSRange(location: NSNotFound, length: 0))
        } else if r < 68 {
            view.deleteBackward(nil)
        } else if r < 72 {
            view.insertNewline(nil)
        } else if r < 86 {
            let moves: [(EditorView) -> Void] = [
                { $0.moveLeft(nil) }, { $0.moveRight(nil) }, { $0.moveUp(nil) }, { $0.moveDown(nil) },
                { $0.moveWordRight(nil) }, { $0.moveToEndOfLine(nil) }, { $0.moveToBeginningOfLine(nil) },
                { $0.moveRightAndModifySelection(nil) }, { $0.moveDownAndModifySelection(nil) },
                { $0.moveToEndOfDocument(nil) }, { $0.moveToBeginningOfDocument(nil) }, { $0.pageDown(nil) },
            ]
            moves[random(moves.count)](view)
        } else {
            let dx = random(4) == 0 ? CGFloat(random(200)) : 0
            view.scroll(by: CGSize(width: dx, height: CGFloat(random(61) - 30) * view.style.rowHeight))
            view.needsDisplay = true
        }
        logState()
        schedule(after: Double(10 + random(110)) / 1000)
    }

    /// State of the active tab (the only one a step changes) and which tab is active.
    private func logState() {
        guard let wc = app.mainWindow, let i = wc.activeIndex, let doc = wc.activeDocument else { return }
        var fields = Self.state(doc, wc.editorView.viewState)
        fields["i"] = i
        fields["t"] = Date().timeIntervalSince1970
        Report.emit("s", fields)
    }

    static func state(_ doc: Document, _ v: EditorView.ViewState) -> [String: Any] {
        let tree = doc.tree
        var h = FNV1a()
        tree.forEachChunk(in: 0..<tree.byteCount) { h.add($0); return true }
        let sel = doc.buffer.selection
        return ["h": String(h.value, radix: 16), "n": tree.byteCount, "sel": [sel.anchor, sel.head],
                "sc": [v.anchor, Double(v.yOffset), Double(v.scrollX)]]
    }

    // MARK: Verify

    private func verify() {
        guard let wc = app.mainWindow else {
            Report.emit("restored", ["count": 0])
            NSApp.terminate(nil)
            return
        }
        Report.emit("restored", ["count": wc.tabs.count, "active": wc.activeIndex ?? -1,
                                 "orphans": app.session?.store.orphans().count ?? -1])
        var i = 0
        while i < wc.tabs.count {
            let tab = wc.tabs[i]
            let before = wc.tabs.count
            wc.activate(i)
            guard wc.tabs.count == before, let doc = tab.document else {
                Report.emit("tab", ["i": i, "error": "failed to load"])
                i += 1
                continue
            }
            var fields = Self.state(doc, wc.editorView.viewState)
            fields["i"] = i
            fields["kind"] = doc.url == nil ? "untitled" : "file"
            if let url = doc.url { fields["path"] = url.resolvingSymlinksInPath().path }
            fields["dirty"] = doc.isDirty
            fields["conflict"] = doc.hasExternalConflict
            fields["missing"] = doc.isMissingOnDisk
            fields["encoding"] = doc.encoding.displayName
            Report.emit("tab", fields)
            i += 1
        }
        // Restored dirty files must save in place through their bookmark, without a panel.
        for (i, tab) in wc.tabs.enumerated() {
            guard let doc = tab.document, doc.url != nil, doc.isDirty else { continue }
            do {
                try doc.save()
                Report.emit("saved", ["i": i, "ok": true])
            } catch {
                Report.emit("saved", ["i": i, "ok": false, "error": "\(error.localizedDescription) \(String(describing: error))"])
            }
        }
        Report.emit("done", [:])
        NSApp.terminate(nil)
    }
}

/// Small deterministic generator for reproducible harness runs.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
