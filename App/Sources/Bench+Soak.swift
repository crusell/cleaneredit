import AppKit
import EditorCore

/// Soak test (PLAN 7 "Soak test"), driven by scripts/soak.sh: `--soak SECONDS --soak-files N` with a named session
/// (autosave on, as in normal use). The script opens N files by Apple Event; the app then repeats cycles of the
/// things a long editing session does, through the editor's own entry points:
/// switch to the next tab, type and delete at a random line, scroll, a literal count and a regex search, undo back
/// to the saved text, and on every second visit to a Markdown tab, open and close the preview. The footprint is
/// sampled about every `--soak-sample` seconds (default 60) at the end of a round of tabs, after the memory-pressure
/// purge (which also drops inactive tabs' highlight trees, so they are rebuilt each round). At the end `FootprintTrend` judges the
/// samples after `--soak-warmup` seconds (default 10% of the run) against `--soak-tolerance` MB (default 3).
/// JSON lines: "soakStart", "soakSample", "soakEnd".
extension Bench {
    static let soakSeconds = LaunchMode.value(of: "--soak").flatMap(Double.init)

    func soakReceived(_ urls: [URL]) {
        app.open(urls)
        let fileTabs = fileTabCount
        let expected = LaunchMode.value(of: "--soak-files").flatMap(Int.init) ?? 1
        guard soak == nil, fileTabs >= expected, let seconds = Bench.soakSeconds else { return }
        soak = SoakRun(bench: self, seconds: seconds)
        soak?.start()
    }
}

@MainActor
final class SoakRun {
    unowned let bench: Bench
    let seconds: Double
    let sampleEvery = LaunchMode.value(of: "--soak-sample").flatMap(Double.init) ?? 60
    let warmup: Double
    let tolerance = LaunchMode.value(of: "--soak-tolerance").flatMap(Double.init) ?? 3
    private var rng = SplitMix64(seed: 9)
    private var t0 = Perf.now()
    private var lastSample = -Double.infinity
    private var times: [Double] = []
    private var samples: [Double] = []
    /// malloc bytes in use (MB) at each sample: not judged, but steadier than footprint for spotting a leak.
    private var mallocSamples: [Double] = []
    private var cycles = 0, keystrokes = 0, searches = 0, previews = 0, markdownVisits = 0
    private var activity: NSObjectProtocol?

    init(bench: Bench, seconds: Double) {
        self.bench = bench
        self.seconds = seconds
        warmup = LaunchMode.value(of: "--soak-warmup").flatMap(Double.init) ?? seconds / 10
    }

    private var wc: MainWindowController? { bench.app.currentWindow }

    func start() {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Soak")
        t0 = Perf.now()
        Report.emit("soakStart", ["seconds": seconds, "tabs": wc?.tabs.count ?? 0, "sampleEvery": sampleEvery,
                                  "warmup": warmup, "toleranceMB": tolerance])
        sampleThenCycle()
    }

    private var elapsed: Double { Perf.now() - t0 }

    /// Samples when due, then runs the next cycle, or ends the run. Samples are taken only after a full round of
    /// tabs (the same tab is active each time) and after the memory-pressure purge (PLAN 3.12) and 2.5 s without
    /// input, so they compare like with like: what stays is what is not a cache.
    private func sampleThenCycle() {
        let roundEnd = cycles % max(1, wc?.tabs.count ?? 1) == 0
        let due = roundEnd && (elapsed - lastSample >= sampleEvery || elapsed >= seconds)
        guard due else { return cycle() }
        bench.app.purgeCaches()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
            let t = elapsed
            lastSample = t
            malloc_zone_pressure_relief(nil, 0)     // trees dropped by the purge may have been freed since
            let mb = Bench.mb(MemoryStats.physFootprint())
            let used = Bench.mb(mstats().bytes_used)
            times.append(t)
            samples.append(mb)
            mallocSamples.append(used)
            Report.emit("soakSample", ["t": (t * 10).rounded() / 10, "footprintMB": mb, "cycles": cycles,
                                       "mallocUsedMB": used,
                                       "keystrokes": keystrokes, "frames": EditorView.framesEncoded,
                                       "loadedTabs": wc?.tabs.filter(\.isLoaded).count ?? 0,
                                       "zones": Self.zoneStats()])
            if t >= seconds { finish() } else { cycle() }
        }
    }

    private func cycle() {
        guard let wc, !wc.tabs.isEmpty else { return finish() }
        cycles += 1
        let next = (wc.activeIndex ?? -1) + 1
        wc.activate(next % wc.tabs.count)
        guard let doc = wc.activeDocument else { return after(0.05) { self.sampleThenCycle() } }
        let view = wc.editorView
        bench.waitFor({ doc.loadProgress == nil && doc.tree.newlinesKnown }, deadline: Perf.now() + 60) { [self] in
            view.renderFrame()
            type(doc, view) {
                self.scroll(view) {
                    self.search(doc) {
                        self.revert(doc, view)
                        view.renderFrame()
                        self.maybePreview(wc, doc) { self.sampleThenCycle() }
                    }
                }
            }
        }
    }

    /// 40 characters and a newline at a random line, one frame each at about 30 per second, then 10 deletions.
    private func type(_ doc: Document, _ view: EditorView, then: @escaping () -> Void) {
        guard doc.isEditable else { return then() }
        let tree = doc.tree
        let known = tree.newlinesKnown && tree.newlineCount > 0
        doc.buffer.setCaret(known ? tree.lineStart(Int(rng.next() % UInt64(tree.newlineCount))) : 0)
        view.selectionChanged()
        var keys: [() -> Void] = (0..<40).map { i in {
            view.insertText(String(UnicodeScalar(UInt8(97 + i % 26))), replacementRange: NSRange(location: NSNotFound, length: 0))
        } }
        keys.append { view.insertNewline(nil) }
        keys += (0..<10).map { _ in { view.deleteBackward(nil) } }
        func step(_ i: Int) {
            guard i < keys.count else { return then() }
            keys[i]()
            view.renderFrame()
            keystrokes += 1
            after(0.033) { step(i + 1) }
        }
        step(0)
    }

    private func scroll(_ view: EditorView, then: @escaping () -> Void) {
        let dy: CGFloat = rng.next() % 2 == 0 ? 60 : -60
        view.runAutoScroll(dx: 0, dy: dy, frames: 120) { _, _ in then() }
    }

    /// A literal count over the whole text and a regex search from the middle, off the main thread like the find bar.
    private func search(_ doc: Document, then: @escaping () -> Void) {
        let tree = doc.tree
        Task { @MainActor in
            if let s = try? TextSearch("e") { _ = try? await s.count(in: tree) }
            if let r = try? TextSearch(#"[0-9]{2,}"#, regex: true) { _ = try? r.next(in: tree, from: tree.byteCount / 2) }
            searches += 2
            then()
        }
    }

    /// Every second visit to a Markdown tab: the preview opens, gets an edit, and closes again.
    private func maybePreview(_ wc: MainWindowController, _ doc: Document, then: @escaping @MainActor () -> Void) {
        guard doc.syntax == .markdown, wc.preview == nil else { return then() }
        markdownVisits += 1
        guard markdownVisits % 2 == 1 else { return then() }
        wc.toggleMarkdownPreview(nil)
        previews += 1
        after(2) {
            wc.editorView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            self.after(1) {
                self.revert(doc, wc.editorView)
                if wc.preview != nil { wc.toggleMarkdownPreview(nil) }
                self.after(0.5, then)
            }
        }
    }

    /// Undo back to the saved text.
    private func revert(_ doc: Document, _ view: EditorView) {
        while doc.isDirty, doc.buffer.undo() {}
        view.textChanged()
    }

    /// Bytes in use and allocated (MB) per malloc zone name, with a count, for telling leaks from fragmentation.
    static func zoneStats() -> [String: [Double]] {
        var addresses: UnsafeMutablePointer<vm_address_t>?
        var count: UInt32 = 0
        guard malloc_get_all_zones(mach_task_self_, nil, &addresses, &count) == KERN_SUCCESS, let addresses else { return [:] }
        var out: [String: [Double]] = [:]
        for i in 0..<Int(count) {
            guard let z = UnsafeMutablePointer<malloc_zone_t>(bitPattern: addresses[i]) else { continue }
            var s = malloc_statistics_t()
            malloc_zone_statistics(z, &s)
            let name = z.pointee.zone_name.map { String(cString: $0) } ?? "?"
            let prev = out[name] ?? [0, 0, 0]
            out[name] = [prev[0] + 1, prev[1] + Bench.mb(Int(s.size_in_use)), prev[2] + Bench.mb(Int(s.size_allocated))]
        }
        return out
    }

    private func finish() {
        let trend = FootprintTrend(times: times, megabytes: samples, warmup: warmup)
        let malloc = FootprintTrend(times: times, megabytes: mallocSamples, warmup: warmup)
        let r = { (x: Double) in (x * 100).rounded() / 100 }
        Report.emit("soakEnd", ["seconds": r(elapsed), "cycles": cycles, "keystrokes": keystrokes, "searches": searches,
                                "previews": previews, "samples": samples.count, "judgedSamples": trend.megabytes.count,
                                "firstMB": samples.first ?? -1, "lastMB": samples.last ?? -1,
                                "maxMB": samples.max() ?? -1, "growthMB": r(trend.growthMB),
                                "slopeMBPerHour": r(trend.slopeMBPerHour), "projectedGrowthMB": r(trend.projectedGrowthMB),
                                "mallocGrowthMB": r(malloc.growthMB), "mallocSlopeMBPerHour": r(malloc.slopeMBPerHour),
                                "toleranceMB": tolerance, "flat": trend.isFlat(toleranceMB: tolerance)])
        if !CommandLine.arguments.contains("--bench-stay") { NSApp.terminate(nil) }
    }

    private func after(_ s: Double, _ f: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { f() } }
    }
}
