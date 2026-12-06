import AppKit
import EditorCore
import SessionCore

/// Hot exit (PLAN 5). Every change to text, selections, scroll, tabs or the window frame schedules a capture:
/// 1 s after the last change, at least every 10 s while changes continue, and right away on tab switch,
/// deactivation, sleep and quit. A capture builds the manifest records and immutable tree snapshots on the main
/// thread (no I/O, no work proportional to text size) and hands them to a serial writer queue, which writes the
/// snapshots of changed untitled/dirty buffers, then the manifest (SessionStore: temp, fsync, rename).
@MainActor
final class SessionController {
    let store: SessionStore
    weak var window: MainWindowController?

    /// PLAN 5 When: 1 s after the last change, at least every 10 s during continuous changes.
    var debounce: CFTimeInterval = 1
    var maxDelay: CFTimeInterval = 10

    private let queue = DispatchQueue(label: "org.cleaneredit.session", qos: .utility)
    private var timer: DispatchWorkItem?
    private var firstChange: CFTimeInterval?
    private var lastChange: CFTimeInterval = 0
    private(set) var generation: UInt64 = 0

    /// Measurement and harness hook, on the main thread after each commit: generation, main-thread capture ms,
    /// writer ms, snapshots written, success.
    var onCommit: ((_ generation: UInt64, _ mainMs: Double, _ writeMs: Double, _ snapshots: Int, _ ok: Bool) -> Void)?

    init(store: SessionStore) {
        self.store = store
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

    /// Captures the session now. `wait` blocks until it is on disk (quit, sleep) and returns whether the write
    /// succeeded; without `wait` it returns true.
    @discardableResult
    func flush(wait: Bool = false) -> Bool {
        timer?.cancel()
        timer = nil
        firstChange = nil
        let start = Perf.now()
        let state = Perf.signposter.beginInterval("session capture")
        generation += 1
        let gen = generation
        var manifest = SessionManifest(generation: gen)
        var writes: [(name: String, tree: PieceTree)] = []
        var newSnapshots: [(tab: String, ref: Tab.SnapshotRef)] = []
        var needBookmarks: [(index: Int, url: URL)] = []
        if let wc = window {
            wc.storeActiveViewState()
            manifest.windowFrame = wc.window.map { NSStringFromRect($0.frame) }
            manifest.activeTab = wc.activeIndex
            for (i, tab) in wc.tabs.enumerated() {
                if let r = tab.record {             // restored and not loaded yet: unchanged
                    manifest.tabs.append(r)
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
                            r.snapshotLength = s.length
                        } else {
                            let ref = Tab.SnapshotRef(name: SessionStore.snapshotName(tab: tab.id, revision: gen),
                                                      length: doc.tree.byteCount, version: doc.buffer.version)
                            writes.append((ref.name, doc.tree))
                            newSnapshots.append((tab.id, ref))
                            tab.pendingSnapshot = ref
                            r.snapshot = ref.name
                            r.snapshotLength = ref.length
                        }
                    } else {
                        tab.snapshot = nil
                        tab.pendingSnapshot = nil
                    }
                }
                manifest.tabs.append(r)
            }
        }
        let mainMs = Perf.ms(Perf.now() - start)
        Perf.signposter.endInterval("session capture", state)

        let store = self.store
        let job: @Sendable () -> Bool = { [weak self, manifest, writes, needBookmarks, newSnapshots] in
            let t0 = Perf.now()
            var m = manifest
            var made: [(tab: String, path: String, data: Data)] = []
            for (i, url) in needBookmarks {
                guard let d = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                    relativeTo: nil) else { continue }
                m.tabs[i].bookmark = d
                made.append((m.tabs[i].id, url.path, d))
            }
            var ok = true
            do {
                for w in writes { try store.writeSnapshot(w.tree, name: w.name) }
                try store.commit(m)
            } catch {
                ok = false
                Perf.log.error("session write failed: \(String(describing: error))")
            }
            let writeMs = Perf.ms(Perf.now() - t0)
            let written = writes.count
            let succeeded = ok
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.committed(ok: succeeded, snapshots: newSnapshots, bookmarks: made)
                    self.onCommit?(gen, mainMs, writeMs, written, succeeded)
                }
            }
            return succeeded
        }
        if wait { return queue.sync(execute: job) }
        queue.async { _ = job() }
        return true
    }

    private func committed(ok: Bool, snapshots: [(tab: String, ref: Tab.SnapshotRef)],
                           bookmarks: [(tab: String, path: String, data: Data)]) {
        guard let wc = window else { return }
        func tab(_ id: String) -> Tab? { wc.tabs.first { $0.id == id } }
        for b in bookmarks { tab(b.tab)?.bookmark = (b.path, b.data) }
        guard ok else { return }
        for s in snapshots {
            // Only the tab's latest capture counts (a newer one may be in flight, or the buffer became clean).
            guard let t = tab(s.tab), t.pendingSnapshot?.name == s.ref.name else { continue }
            t.snapshot = s.ref
            t.pendingSnapshot = nil
        }
    }

    // MARK: Recover… (PLAN 5 Crash safety)

    var hasOrphans: Bool { store.hasOrphans }
}
