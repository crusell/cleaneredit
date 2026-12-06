import AppKit
import CryptoKit
import EditorCore
import SessionCore

/// Hot-exit harness (PLAN 8 Phase 2 exit criterion), driven by scripts/hotexit-harness.sh. JSON lines on stdout.
///
/// `--hotexit-drive --seed N --files K`: the script opens K files by Apple Event (sandbox grants, as from Finder);
/// the driver adds Untitled tabs, then edits, moves the caret, scrolls and switches tabs at random through the
/// editor's own commands, logging the active tab's state (text hash, selection, scroll) after each step and the
/// window layout after each change to it, until the script kills the process with SIGKILL. Tabs are identified
/// by their session id, which a restore keeps.
/// `--hotexit-verify`: a normal launch restores the session; the harness reports every window and tab, then saves
/// every dirty file tab through its restored bookmark (no panel) and quits.
/// `--large` (Phase 3): one of the files is a 1 GB clone of the log fixture (`big.log`). Before "ready" it is
/// edited in the middle and the session is written, so every kill leaves a dirty 1 GB buffer; tab switches go to
/// it half the time, and it sometimes gets 64 KB pastes. Large buffers are identified by a digest of their piece
/// spans (plus the added bytes) instead of a hash of 1 GB of text; verify also reports its SHA-256.
/// `--folder` (Phase 5): the script also opens the files' directory as the window's folder (same Apple Event);
/// "ready" waits for its bookmark, and verify reports the restored folder and its index once built.
/// `--windows W` (Phase 8): the script opens W folders (and their files) in one Apple Event; the first folder
/// goes to the current window and each further one to a new window (PLAN 3.13). The driver moves each file into
/// the window of its folder, adds 2 Untitled tabs per window, and also switches windows and moves tabs between
/// windows at random.
@MainActor
final class HotExitHarness {
    private unowned let app: AppDelegate
    private let expectedFiles = Int(LaunchMode.value(of: "--files") ?? "") ?? 14
    private let windowCount = Int(LaunchMode.value(of: "--windows") ?? "") ?? 1
    private var rng: SplitMix64
    /// One run in four types without pauses or tab switches, so the 10 s maximum delay is what bounds the loss.
    private let continuous: Bool
    private var ready = false
    private let large = CommandLine.arguments.contains("--large")
    private let folder = CommandLine.arguments.contains("--folder") || CommandLine.arguments.contains("--windows")
    private var windows: [MainWindowController] { app.windows.controllers }
    private var bigIndex: Int? { app.currentWindow?.tabs.firstIndex { $0.url?.lastPathComponent == "big.log" } }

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
        let files = windows.reduce(0) { $0 + $1.tabs.filter { $0.url != nil }.count }
        guard !ready, windows.count >= windowCount, files >= expectedFiles else { return }
        // The folders' bookmarks are made in the background; the session must hold them before the kill window opens.
        if folder, windows.contains(where: { $0.folder?.bookmark == nil || $0.folder?.index.isBuilt != true }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.received(urls) }
            return
        }
        ready = true
        if windowCount > 1 {
            // Each file goes to the window of its folder (a move between windows, PLAN 3.13).
            for wc in windows {
                for tab in wc.tabs {
                    guard let url = tab.url, let target = windows.first(where: { w in
                        w.folder.map { url.resolvingSymlinksInPath().path.hasPrefix(FolderController.realPath($0.url) + "/") } ?? false
                    }), target !== wc else { continue }
                    app.windows.move(tab, to: target)
                }
            }
            for wc in windows {
                for k in 0..<2 { wc.add(Tab(document: Document()), activate: false, at: min(wc.tabs.count, k * 2 + 1)) }
            }
        } else if let wc = windows.first {
            for k in 0..<6 { wc.add(Tab(document: Document()), activate: false, at: min(wc.tabs.count, k * 3 + 1)) }
        }
        // The whole layout is on disk before editing starts, so every kill can expect all of it.
        app.session?.flush(wait: true)
        var meta: [String: Any] = [:]
        for wc in windows {
            for t in wc.tabs {
                var m: [String: String] = ["kind": "untitled"]
                if let url = t.url { m = ["kind": "file", "path": url.resolvingSymlinksInPath().path] }
                meta[t.id] = m
            }
        }
        Report.emit("ready", ["tabs": meta, "windows": layout(), "t": Date().timeIntervalSince1970])
        logState()
        if large, let big = bigIndex, let wc = app.currentWindow {
            // Dirty the 1 GB buffer and get it on disk before the kill window opens.
            wc.activate(big)
            if let doc = wc.activeDocument {
                doc.buffer.setCaret(doc.tree.lineStart(containing: doc.tree.byteCount / 2) ?? 0)
                wc.editorView.revealCaret()
                wc.editorView.insertText("BIG EDIT ", replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            logState()
            app.session?.flush(wait: true)
            Report.emit("bigReady", ["t": Date().timeIntervalSince1970])
        }
        schedule(after: 0.05)
    }

    /// Windows front to back: folder, tab ids in order, active tab id.
    private func layout() -> [[String: Any]] {
        windows.map { wc in
            ["folder": Self.json(wc.folder.map { FolderController.realPath($0.url) }), "tabs": wc.tabs.map(\.id),
             "active": Self.json(wc.activeTab?.id)]
        }
    }

    /// A JSON string or null.
    private static func json(_ s: String?) -> Any { s.map { $0 as Any } ?? NSNull() }

    /// The layout changed in a way the session captures at once (tab switch, tab moved to another window).
    private func logLayout() {
        Report.emit("L", ["windows": layout(), "t": Date().timeIntervalSince1970])
    }

    private func schedule(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.step() }
    }

    private func random(_ n: Int) -> Int { Int(rng.next() % UInt64(n)) }

    private func step() {
        guard var wc = app.currentWindow else { return }
        if wc.activeDocument == nil, let other = windows.first(where: { $0.activeDocument != nil }) {
            app.windows.focus(other)
            wc = other
        }
        guard let doc = wc.activeDocument else { return }
        let view = wc.editorView
        let r = random(100)
        if !continuous && r < 4 {
            schedule(after: 1.2 + Double(random(1300)) / 1000)     // a pause longer than the debounce interval
            return
        }
        if !continuous && r < 16 {
            if windowCount > 1 && r < 10 {
                if r < 7 {
                    // Another window comes forward (only the debounce captures the order; not checked).
                    app.windows.focus(windows[random(windows.count)])
                } else if wc.tabs.count > 1, let tab = wc.activeTab {
                    // The active tab moves to another window (captured at once, like a tab switch).
                    let others = windows.filter { $0 !== wc }
                    let target = others[random(others.count)]
                    app.windows.move(tab, to: target, at: random(target.tabs.count + 1))
                    logLayout()
                }
            } else {
                wc.activate(large && random(2) == 0 ? (bigIndex ?? 0) : random(wc.tabs.count))
                logLayout()
            }
        } else if large && r < 19 && doc.tree.byteCount >= ByteSource.smallFileLimit {
            let paste = String(repeating: "pasted line of 32 bytes ....\n", count: 2048)    // 64 KB
            view.insertText(paste, replacementRange: NSRange(location: NSNotFound, length: 0))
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

    /// State of the current window's active tab (the only one a step changes), by tab id.
    private func logState() {
        guard let wc = app.currentWindow, let tab = wc.activeTab, let doc = wc.activeDocument else { return }
        var fields = Self.state(doc, wc.editorView.viewState)
        fields["id"] = tab.id
        fields["t"] = Date().timeIntervalSince1970
        Report.emit("s", fields)
    }

    static func state(_ doc: Document, _ v: EditorView.ViewState) -> [String: Any] {
        let tree = doc.tree
        let sel = doc.buffer.selection
        return ["h": digest(tree), "n": tree.byteCount, "sel": [sel.anchor, sel.head],
                "sc": [v.anchor, Double(v.yOffset), Double(v.scrollX)]]
    }

    /// FNV-1a of the text; for large buffers (cloned original, so the original's bytes never change) FNV-1a of
    /// the piece spans (source byte, offset and length as little-endian UInt64) and the added bytes, prefixed "p".
    static func digest(_ tree: PieceTree) -> String {
        var h = FNV1a()
        guard tree.byteCount >= ByteSource.smallFileLimit else {
            tree.forEachChunk(in: 0..<tree.byteCount) { h.add($0); return true }
            return String(h.value, radix: 16)
        }
        for s in tree.spans() {
            var rec: [UInt8] = [s.source.rawValue]
            for v in [UInt64(s.offset), UInt64(s.length)] { for k in 0..<8 { rec.append(UInt8(truncatingIfNeeded: v >> (8 * k))) } }
            h.add(rec)
            if s.source == .add { tree.add.forEachRun(in: s.offset..<(s.offset + s.length)) { h.add($0) } }
        }
        return "p" + String(h.value, radix: 16)
    }

    static func sha256(_ tree: PieceTree) -> String {
        var sha = SHA256()
        tree.forEachChunk(in: 0..<tree.byteCount) { sha.update(bufferPointer: $0); return true }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Verify

    private func verify(waited: Int = 0) {
        // Restored folders: reported once their indexes are built (at most 10 s).
        if windows.contains(where: { $0.folder.map { !$0.index.isBuilt } ?? false }), waited < 500 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.verify(waited: waited + 1) }
            return
        }
        Report.emit("restored", ["count": windows.reduce(0) { $0 + $1.tabs.count },
                                 "orphans": app.session?.store.orphans().count ?? -1,
                                 "windows": windows.map { wc -> [String: Any] in
                                     ["folder": Self.json(wc.folder.map { FolderController.realPath($0.url) }),
                                      "folderFiles": wc.folder.map { $0.index.snapshot.count } ?? -1,
                                      "sidebar": wc.isSidebarVisible, "tabs": wc.tabs.map(\.id),
                                      "active": Self.json(wc.activeTab?.id)]
                                 }])
        for wc in windows {
            var i = 0
            while i < wc.tabs.count {
                let tab = wc.tabs[i]
                let before = wc.tabs.count
                let t0 = Perf.now()
                wc.activate(i)
                let activateMs = Perf.ms(Perf.now() - t0)
                guard wc.tabs.count == before, let doc = tab.document else {
                    Report.emit("tab", ["id": tab.id, "error": "failed to load"])
                    if wc.tabs.count == before { i += 1 }
                    continue
                }
                var fields = Self.state(doc, wc.editorView.viewState)
                fields["id"] = tab.id
                fields["kind"] = doc.url == nil ? "untitled" : "file"
                if let url = doc.url { fields["path"] = url.resolvingSymlinksInPath().path }
                fields["dirty"] = doc.isDirty
                fields["conflict"] = doc.hasExternalConflict
                fields["missing"] = doc.isMissingOnDisk
                fields["encoding"] = doc.encoding.displayName
                if doc.tree.byteCount >= ByteSource.smallFileLimit {
                    fields["journal"] = doc.restoredFromJournal
                    fields["activateMs"] = activateMs
                    fields["loadMs"] = tab.loadMs ?? -1
                    fields["sha"] = Self.sha256(doc.tree)
                }
                Report.emit("tab", fields)
                i += 1
            }
        }
        // Restored dirty files must save in place through their bookmark, without a panel.
        for tab in windows.flatMap(\.tabs) {
            guard let doc = tab.document, doc.url != nil, doc.isDirty else { continue }
            do {
                let t0 = Perf.now()
                try doc.save()
                Report.emit("saved", ["id": tab.id, "ok": true, "ms": Perf.ms(Perf.now() - t0), "bytes": doc.tree.byteCount])
            } catch {
                Report.emit("saved", ["id": tab.id, "ok": false, "error": "\(error.localizedDescription) \(String(describing: error))"])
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
