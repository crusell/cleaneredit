import AppKit
import EditorCore
import SessionCore

/// Hot exit (PLAN 5). Every change to text, selections, scroll, tabs or a window frame schedules a capture:
/// 1 s after the last change, at least every 10 s while changes continue, and right away on tab switch,
/// deactivation, sleep and quit. A capture builds the manifest records and immutable tree snapshots on the main
/// thread (no I/O, no work proportional to text size) and hands them to a serial writer queue, which writes the
/// snapshots of changed untitled/dirty buffers, then the manifest (SessionStore: temp, fsync, rename).
///
/// Two tiers (PLAN 5): buffers under `ByteSource.smallFileLimit` are written as full text; larger ones as a
/// journal: the original (the clone or transcoded copy the document maps, or a small in-memory original written
/// once), the add buffer (fsynced if file-backed, else only its new bytes appended) and a piece list of a few KB.
/// The writer falls back to full text when a journal file has gone (a retired clone that undo brought back).
@MainActor
final class SessionController {
    let store: SessionStore
    /// Every window is captured, front to back (PLAN 3.13).
    weak var windows: WindowManager?

    /// PLAN 5 When: 1 s after the last change, at least every 10 s during continuous changes.
    var debounce: CFTimeInterval = 1
    var maxDelay: CFTimeInterval = 10

    private let queue = DispatchQueue(label: "org.cleaneredit.session", qos: .utility)
    private var timer: DispatchWorkItem?
    private var firstChange: CFTimeInterval?
    private var lastChange: CFTimeInterval = 0
    private(set) var generation: UInt64 = 0
    /// Container files documents no longer use (`ContainerFiles`), deleted once no generation references them.
    private var retiring: Set<String> = []

    /// Measurement and harness hook, on the main thread after each commit: generation, main-thread capture ms,
    /// writer ms, snapshots written, success.
    var onCommit: ((_ generation: UInt64, _ mainMs: Double, _ writeMs: Double, _ snapshots: Int, _ ok: Bool) -> Void)?

    init(store: SessionStore) {
        self.store = store
        ContainerFiles.sink = { [weak self] path in
            guard let self else { return }          // ending: the next launch's cleanup deletes it
            if let name = self.nameInBuffers(path) {
                self.retiring.insert(name)
                self.noteChange()
            } else {
                unlink(path)
            }
        }
    }

    /// The file name of `path` if it is directly in the store's `buffers/`, else nil.
    private func nameInBuffers(_ path: String?) -> String? {
        guard let path else { return nil }
        let u = URL(fileURLWithPath: path).standardizedFileURL
        return u.deletingLastPathComponent().path == store.buffers.standardizedFileURL.path ? u.lastPathComponent : nil
    }

    /// Reads the last session (PLAN 3.12: before anything else). Orphaned snapshots are set aside for Recover….
    func load() -> SessionStore.Loaded? {
        let loaded = store.load()
        generation = loaded?.manifest.generation ?? 0
        if loaded?.fromBackup == true { Perf.log.error("session manifest unreadable; restored the previous generation") }
        return loaded
    }

    /// Schedules a capture (debounced).
    /// Hot path (every keystroke and scroll event): only records the time; one pending timer re-checks the deadline.
    func noteChange() {
        let now = Perf.now()
        lastChange = now
        if firstChange == nil { firstChange = now }
        if timer == nil { schedule(after: debounce) }
    }

    private func schedule(after delay: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.timerFired() } }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func timerFired() {
        guard let first = firstChange else { timer = nil; return }
        let remaining = min(lastChange + debounce, first + maxDelay) - Perf.now()
        if remaining > 0 { schedule(after: remaining) } else { flush() }
    }

    /// Set while the windows of the last session are recreated: a capture of only some of them would commit a
    /// generation without the others' snapshots, and the one after it would delete them. Captured once at the end.
    var isRestoring = false {
        didSet { if oldValue && !isRestoring { flush() } }
    }

    /// Captures the session now. `wait` blocks until it is on disk (quit, sleep) and returns whether the write
    /// succeeded; without `wait` it returns true.
    @discardableResult
    func flush(wait: Bool = false) -> Bool {
        if isRestoring { return true }
        timer?.cancel()
        timer = nil
        firstChange = nil
        let start = Perf.now()
        let state = Perf.signposter.beginInterval("session capture")
        generation += 1
        let gen = generation
        var manifest = SessionManifest(generation: gen)
        var writes: [Write] = []
        var newSnapshots: [(tab: String, ref: Tab.SnapshotRef)] = []
        var needBookmarks: [(index: Int, url: URL)] = []
        var tabIndex = 0          // across windows: writes and bookmarks address `manifest.tabs` through it
        var windowRecords: [WindowRecord] = []
        for wc in windows?.controllers ?? [] {
            wc.storeActiveViewState()
            var w = WindowRecord()
            if let window = wc.window {
                w.frame = NSStringFromRect(wc.isFullScreen ? wc.normalFrame ?? window.frame : window.frame)
                w.isFullScreen = wc.isFullScreen
                if let screen = window.screen, let id = screen.displayID {
                    w.screen = ScreenRecord(displayID: id, frame: NSStringFromRect(screen.visibleFrame))
                }
            }
            if let f = wc.folder {
                w.folderPath = f.url.path
                w.folderBookmark = f.bookmark
                w.sidebarHidden = !wc.isSidebarVisible
            }
            w.sidebarWidth = Double(wc.sidebarWidth)
            // Results tabs are not part of the session; the active index counts document tabs only.
            let documentTabs = wc.tabs.filter { $0.findResults == nil }
            w.activeTab = wc.activeTab.flatMap { a in documentTabs.firstIndex { $0 === a } }
                ?? (documentTabs.isEmpty ? nil : 0)
            for tab in documentTabs {
                let i = tabIndex
                tabIndex += 1
                if let r = tab.record {             // restored and not loaded yet: unchanged
                    w.tabs.append(r)
                    continue
                }
                var r = TabRecord(id: tab.id, path: tab.url?.path)
                let v = tab.viewState
                r.scrollAnchor = v.anchor
                r.scrollY = Double(v.yOffset)
                r.scrollX = Double(v.scrollX)
                if let url = tab.url {
                    if let b = tab.bookmark, b.path == url.path { r.bookmark = b.data } else { needBookmarks.append((i, url)) }
                }
                if let doc = tab.document {
                    r.encoding = doc.encoding.encoding.rawValue
                    r.hasBOM = doc.encoding.hasBOM
                    r.isReadOnly = doc.isReadOnly
                    r.isDirty = doc.isDirty
                    r.isMissingOnDisk = doc.isMissingOnDisk
                    r.fingerprint = doc.baseFingerprint
                    let sel = doc.buffer.selection
                    r.selectionAnchor = sel.anchor
                    r.selectionHead = sel.head
                    if doc.url == nil ? doc.tree.byteCount > 0 : doc.isDirty {
                        if let s = tab.snapshot, s.version == doc.buffer.version {
                            r.snapshot = s.name
                            r.snapshotLength = s.name == nil ? nil : s.length
                            r.journal = s.journal
                        } else {
                            let tree = doc.tree
                            var ref: Tab.SnapshotRef
                            if let plan = journalPlan(tab, tree, generation: gen) {
                                ref = Tab.SnapshotRef(name: nil, journal: plan.record, length: tree.byteCount,
                                                      version: doc.buffer.version, capture: gen)
                                writes.append(Write(index: i, tab: tab.id, tree: tree, journal: plan,
                                                    fallbackName: SessionStore.snapshotName(tab: tab.id, revision: gen)))
                                r.journal = plan.record
                            } else {
                                ref = Tab.SnapshotRef(name: SessionStore.snapshotName(tab: tab.id, revision: gen), journal: nil,
                                                      length: tree.byteCount, version: doc.buffer.version, capture: gen)
                                writes.append(Write(index: i, tab: tab.id, tree: tree, journal: nil,
                                                    fallbackName: ref.name!))
                                r.snapshot = ref.name
                                r.snapshotLength = ref.length
                            }
                            newSnapshots.append((tab.id, ref))
                            tab.pendingSnapshot = ref
                        }
                    } else {
                        tab.snapshot = nil
                        tab.pendingSnapshot = nil
                    }
                }
                w.tabs.append(r)
            }
            windowRecords.append(w)
        }
        manifest.windows = windowRecords
        let retire = retiring
        let mainMs = Perf.ms(Perf.now() - start)
        Perf.signposter.endInterval("session capture", state)

        let store = self.store
        let job: @Sendable () -> Bool = { [weak self, manifest, writes, needBookmarks, newSnapshots] in
            let t0 = Perf.now()
            var m = manifest
            // Flat tab index (as in `manifest.tabs`) to (window, tab).
            var slots: [(Int, Int)] = []
            for (w, win) in m.windows.enumerated() { for t in win.tabs.indices { slots.append((w, t)) } }
            var snapshots = newSnapshots
            var made: [(tab: String, path: String, data: Data)] = []
            for (i, url) in needBookmarks {
                guard let d = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                    relativeTo: nil) else { continue }
                let (w, t) = slots[i]
                m.windows[w].tabs[t].bookmark = d
                made.append((m.windows[w].tabs[t].id, url.path, d))
            }
            var ok = true
            var deleted: Set<String> = []
            var addWritten: [(tab: String, written: Int)] = []
            do {
                for w in writes {
                    if let plan = w.journal, let written = try SessionController.writeJournal(plan, w.tree, store: store) {
                        if let n = written { addWritten.append((w.tab, n)) }
                    } else {
                        // Small tier, or a journal whose files are gone: full text.
                        try store.writeSnapshot(w.tree, name: w.fallbackName)
                        let (wi, ti) = slots[w.index]
                        m.windows[wi].tabs[ti].journal = nil
                        m.windows[wi].tabs[ti].snapshot = w.fallbackName
                        m.windows[wi].tabs[ti].snapshotLength = w.tree.byteCount
                        if let k = snapshots.firstIndex(where: { $0.tab == w.tab }) {
                            let old = snapshots[k].ref
                            snapshots[k].ref = Tab.SnapshotRef(name: w.fallbackName, journal: nil, length: old.length,
                                                               version: old.version, capture: old.capture)
                        }
                    }
                }
                deleted = try store.commit(m, retiring: retire)
            } catch {
                ok = false
                Perf.log.error("session write failed: \(String(describing: error))")
            }
            let writeMs = Perf.ms(Perf.now() - t0)
            let written = writes.count
            let succeeded = ok
            let committedSnapshots = snapshots
            let removed = deleted
            let adds = addWritten
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.retiring.subtract(removed)
                    self.committed(ok: succeeded, snapshots: committedSnapshots, bookmarks: made, addWritten: adds)
                    self.onCommit?(gen, mainMs, writeMs, written, succeeded)
                }
            }
            return succeeded
        }
        if wait { return queue.sync(execute: job) }
        queue.async { _ = job() }
        return true
    }

    /// One buffer to write: a journal (large tier) or, without one or when it cannot be written, full text.
    private struct Write: @unchecked Sendable {
        let index: Int
        let tab: String
        let tree: PieceTree
        let journal: JournalPlan?
        let fallbackName: String
    }

    /// What a large-tier capture writes besides the piece list (PLAN 5 Two tiers).
    struct JournalPlan: @unchecked Sendable {
        var record: JournalRecord
        /// The original is outside the container: written once now.
        var writeOriginal: ByteSource?
        /// File-backed add buffer: fsync it. Otherwise write its bytes `addRange` to `record.add`.
        var syncAdd: Bool
        var addRange: Range<Int>
    }

    /// The journal for `tree` if it is large; nil means a full-text snapshot (small buffers). An original outside
    /// the container (a small file read into memory, or a large file mapped in place because it could not be
    /// cloned) is written into it once, from the bytes the document sees. Main thread; no I/O, no work
    /// proportional to the text.
    private func journalPlan(_ tab: Tab, _ tree: PieceTree, generation gen: UInt64) -> JournalPlan? {
        guard tree.byteCount >= ByteSource.smallFileLimit else { return nil }
        let original = tree.original
        var originalName: String?
        var writeOriginal: ByteSource?
        if original.count == 0 {
            originalName = nil
        } else if let name = nameInBuffers(original.path) {                      // clone, transcoded copy, restored
            originalName = name
        } else if let s = tab.sessionOriginal, s.source === original {
            originalName = s.name
        } else {
            let name = "\(tab.id).\(gen).orig"
            tab.sessionOriginal.map { old in ContainerFiles.retire(store.snapshotPath(old.name)) }
            tab.sessionOriginal = (original, name)
            originalName = name
            writeOriginal = original
        }
        let add = tree.add
        let addCount = add.count
        var addName: String
        var syncAdd = false
        var addRange = 0..<0
        if let name = nameInBuffers(add.path) {
            addName = name
            syncAdd = true
        } else {
            if tab.sessionAdd == nil || tab.sessionAdd!.buffer !== add {
                tab.sessionAdd.map { old in ContainerFiles.retire(store.snapshotPath(old.name)) }
                tab.sessionAdd = (add, "\(tab.id).\(gen).add", 0)
            }
            addName = tab.sessionAdd!.name
            addRange = tab.sessionAdd!.written..<addCount
        }
        let record = JournalRecord(original: originalName, originalLength: original.count, add: addName,
                                   addLength: addCount, pieces: SessionStore.piecesName(tab: tab.id, revision: gen),
                                   length: tree.byteCount)
        return JournalPlan(record: record, writeOriginal: writeOriginal, syncAdd: syncAdd, addRange: addRange)
    }

    /// Writes a journal (writer queue). Returns nil if a file it references is gone (the caller writes full text
    /// instead), else the add-buffer length now written to the session's add file (nil inside: file-backed).
    nonisolated private static func writeJournal(_ plan: JournalPlan, _ tree: PieceTree,
                                                 store: SessionStore) throws -> Int?? {
        let j = plan.record
        if let o = plan.writeOriginal, let name = j.original { try store.writeOriginal(o, name: name) }
        if let name = j.original, access(store.snapshotPath(name), F_OK) != 0 { return nil }
        var written: Int?
        if plan.syncAdd {
            guard access(store.snapshotPath(j.add), F_OK) == 0 else { return nil }
            guard tree.add.sync() else { throw SessionStoreError.system(errno) }
        } else {
            try store.writeAdd(tree.add, range: plan.addRange, name: j.add)
            written = plan.addRange.upperBound
        }
        try store.writePieces(tree.spans(), addLength: j.addLength, name: j.pieces)
        return .some(written)
    }

    private func committed(ok: Bool, snapshots: [(tab: String, ref: Tab.SnapshotRef)],
                           bookmarks: [(tab: String, path: String, data: Data)], addWritten: [(tab: String, written: Int)]) {
        // By id in any window: a tab may have moved to another window since the capture.
        func tab(_ id: String) -> Tab? { windows?.locate(tabID: id)?.1 }
        for b in bookmarks { tab(b.tab)?.bookmark = (b.path, b.data) }
        guard ok else { return }
        for a in addWritten {
            if let t = tab(a.tab), let s = t.sessionAdd, a.written > s.written { t.sessionAdd!.written = a.written }
        }
        for s in snapshots {
            // Only the tab's latest capture counts (a newer one may be in flight, or the buffer became clean).
            // Matched by capture generation: journals have no snapshot name, and a journal written as full text
            // changes its name.
            guard let t = tab(s.tab), let p = t.pendingSnapshot, p.capture == s.ref.capture else { continue }
            t.snapshot = s.ref
            t.pendingSnapshot = nil
        }
    }

    // MARK: Recover… (PLAN 5 Crash safety)

    var hasOrphans: Bool { store.hasOrphans }
}
