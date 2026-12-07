import AppKit
import EditorCore

/// Phase 0 measurements (PLAN 7), driven by scripts/measure.sh: empty-window first frame and footprint, then for
/// each file opened by Apple Event: open to first presented frame, line index time, a scripted scroll with per-frame
/// CPU/GPU times, jump to end, footprint. Everything goes to stdout as JSON lines.
@MainActor
final class Bench {
    unowned let app: AppDelegate
    private var queue: [URL] = []
    var busy = false
    /// Folders measured (`Bench+Folder.swift`).
    var foldersMeasured = 0
    /// Extra windows measured (`Bench+Windows.swift`).
    var windowsMeasured = false
    /// The soak run, once its files are open (`Bench+Soak.swift`).
    var soak: SoakRun?
    private var started = false
    private var opened: [Document] = []
    private let frames = Int(LaunchMode.value(of: "--frames") ?? "") ?? 600

    init(app: AppDelegate) {
        self.app = app
        // A locked screen is never composited: no display passes, no present timestamps. Measure offscreen then.
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        screenLocked = locked
        // CE_BENCH_OFFSCREEN=1 too: Screen Sharing sessions give no usable present timestamps (scripts/perf-gate.sh).
        EditorView.renderOffscreen = locked || CommandLine.arguments.contains("--offscreen")
            || ProcessInfo.processInfo.environment["CE_BENCH_OFFSCREEN"] == "1"
        // Default settings, not the user's (minimap, folder excludes): the Release build shares the installed app's
        // defaults. Set before any window reads them.
        let suite = "org.cleaneredit.CleanerEdit.bench"
        if let d = UserDefaults(suiteName: suite) {
            d.removePersistentDomain(forName: suite)
            Preferences.defaults = d
        }
    }

    private let screenLocked: Bool
    /// Keeps App Nap from throttling the app (and its background parses) while it measures unattended.
    private var activity: NSObjectProtocol?

    func start() {
        started = true
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Benchmark")
        busy = true
        let t0 = Perf.now()
        Report.emit("config", ["screenLocked": screenLocked, "renderTarget": EditorView.renderOffscreen ? "offscreen" : "layer",
                               "frameMetric": EditorView.renderOffscreen ? "GPU completion" : "present",
                               "shaderLoadMs": Renderer.shared.map { _ in Renderer.shaderLoadMs } ?? -1,
                               "cores": ProcessInfoLite.activeCores,
                               // LSEnvironment (project.yml); scripts that run the binary directly export it.
                               "mallocSpaceEfficient": ProcessInfo.processInfo.environment["MallocSpaceEfficient"] == "1"])
        // Restored-session and soak runs (Bench+Session.swift, Bench+Soak.swift).
        if Bench.sessionMakeCount != nil || Bench.soakSeconds != nil { busy = false; return }
        if Bench.sessionRestore { return measureRestore() }
        let empty = app.openUntitled { [weak self] presented in
            let processStart = Bench.processStartUptime()
            var fields: [String: Any] = ["openToFrameMs": Perf.ms(presented - t0)]
            if let processStart { fields["processStartToPresentMs"] = Perf.ms(presented - processStart) }
            fields["footprintImmediateMB"] = Bench.mb(MemoryStats.physFootprint())
            // Footprint right after launch includes transient allocations that are returned within ~2 s;
            // the settled value is sampled after 3 s idle.
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                fields["footprintMB"] = Bench.mb(MemoryStats.physFootprint())
                Report.emit("emptyWindow", fields)
                guard let self else { return }
                if let n = Bench.windowsToMeasure {
                    return self.measureWindows(n) {
                        self.busy = false
                        self.next()
                    }
                }
                self.busy = false
                self.next()
            }
        }
        drawFirstFrameIfOffscreen(empty)
        // Run from a shell, the app is not activated: its window opens behind others, is occluded, and occluded
        // windows do not draw (MainWindowController.isHiddenFromScreen). Put it in front so frames are presented.
        if !EditorView.renderOffscreen, let w = app.currentWindow?.window {
            NSApp.activate(ignoringOtherApps: true)
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Report.emit("windowVisible", ["visible": w.occlusionState.contains(.visible)])
            }
        }
    }

    /// Offscreen runs get no display pass from AppKit, so the first frame is drawn directly.
    func drawFirstFrameIfOffscreen(_ tab: Tab?) {
        guard EditorView.renderOffscreen, tab != nil, let view = app.currentWindow?.editorView else { return }
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
    }

    func enqueue(_ urls: [URL]) {
        if Bench.sessionMakeCount != nil { return makeSession(urls) }
        if Bench.soakSeconds != nil { return soakReceived(urls) }
        queue.append(contentsOf: urls)
        next()
    }

    func next() {
        guard started, !busy else { return }
        guard !queue.isEmpty else {
            if !opened.isEmpty || foldersMeasured > 0 || windowsMeasured { finish() }
            return
        }
        busy = true
        let url = queue.removeFirst()
        if url.isDirectory { return measureFolder(url) }
        let t0 = Perf.now()
        let signpost = Perf.signposter.beginInterval("OpenToFirstPaint")
        var tabRef: Tab?
        tabRef = app.open(url) { [weak self] presented in
            Perf.signposter.endInterval("OpenToFirstPaint", signpost)
            guard let self, let doc = tabRef?.document, let view = self.app.currentWindow?.editorView else { return }
            self.measure(doc, view, firstPaintMs: Perf.ms(presented - t0))
        }
        drawFirstFrameIfOffscreen(tabRef)
        if tabRef == nil {
            Report.emit("openFailed", ["file": url.lastPathComponent])
            busy = false
            next()
        }
    }

    private func measure(_ doc: Document, _ view: EditorView, firstPaintMs: Double) {
        opened.append(doc)
        var fields: [String: Any] = ["file": doc.displayName, "firstPaintMs": firstPaintMs,
                                     "cloned": doc.clonePath != nil, "documentOpenMs": doc.openMs,
                                     "firstFrameCPUMs": view.lastFrameCPUms]
        // A large non-UTF-8 file transcodes in the background first (PLAN 3.9); the first paint is its empty tab.
        let t0 = Perf.now()
        waitFor({ doc.loadProgress == nil }, deadline: Perf.now() + 120) {
            if doc.transcodedPath != nil {
                fields["transcodeMs"] = Perf.ms(Perf.now() - t0)
                fields["encoding"] = doc.encoding.displayName
                view.renderFrame()
            }
            fields["bytes"] = doc.tree.byteCount
            fields["pieces"] = doc.tree.pieceCount
            self.measureLoaded(doc, view, fields)
        }
    }

    private func measureLoaded(_ doc: Document, _ view: EditorView, _ initial: [String: Any]) {
        var fields = initial
        waitForIndex(doc, deadline: Perf.now() + 30) {
            fields["lineIndexMs"] = doc.lineIndexMs ?? 0
            fields["lines"] = doc.tree.newlinesKnown ? doc.tree.newlineCount + 1 : -1
            // A file whose first row is one giant line scrolls horizontally, others vertically.
            let longLine = view.rows.first.map { $0.lineEnd - $0.lineStart > EditorView.segmentBytes } ?? false
            let (dx, dy): (CGFloat, CGFloat) = longLine ? (2000, 0) : (0, 60)
            fields["scroll"] = longLine ? "horizontal 2000pt/frame" : "vertical 60pt/frame"
            view.runAutoScroll(dx: dx, dy: dy, frames: self.frames) { cpu, gpu in
                fields["frames"] = cpu.count
                fields["cpuFrameMs"] = Bench.stats(cpu)
                // GPU completion handlers can still be in flight; give them a moment.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    fields["gpuFrameMs"] = Bench.stats(gpu.values)
                    fields["shapedLinesLastFrame"] = view.shaper.shapedThisFrame
                    self.jumps(view, into: &fields)
                    self.search(doc, into: &fields)
                    self.saveStream(doc, into: &fields)
                    self.typing(doc, view, into: &fields)
                    fields["footprintImmediateMB"] = Bench.mb(MemoryStats.physFootprint())
                    DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                        fields["footprintMB"] = Bench.mb(MemoryStats.physFootprint())
                        Report.emit("file", fields)
                        // Phase 6: highlighted files (PLAN 8, Syntax highlighting exit criteria).
                        if doc.highlighter != nil {
                            return self.measureHighlight(doc, view) { h in
                                Report.emit("highlight", h)
                                // Phase 7: Markdown preview (PLAN 8, Markdown exit criteria).
                                guard doc.syntax == .markdown else { self.busy = false; return self.next() }
                                self.measureMarkdown(doc, view) { m in
                                    Report.emit("markdown", m)
                                    self.busy = false
                                    self.next()
                                }
                            }
                        }
                        // Phase 4 measurements on the log fixture only (PLAN 6, Power editing exit criteria).
                        guard doc.displayName.hasSuffix(".log") else { self.busy = false; return self.next() }
                        self.power(doc, view) { power in
                            Report.emit("power", power)
                            self.busy = false
                            self.next()
                        }
                    }
                }
            }
        }
    }

    /// Jump to end and to the middle (line index ready): time from request to an encoded frame.
    private func jumps(_ view: EditorView, into fields: inout [String: Any]) {
        let total = view.tree.byteCount
        for (name, offset) in [("jumpEndMs", total), ("jumpMiddleMs", total / 2), ("jumpStartMs", 0)] {
            let t0 = Perf.now()
            view.scrollTo(offset: offset)
            view.renderFrame()
            fields[name] = Perf.ms(Perf.now() - t0)
        }
    }

    /// Keystroke to encoded frame (PLAN 7: < 8 ms app time, p99): 200 characters typed in the middle of the
    /// document through NSTextInputClient, one frame each, then undone so the document is clean again.
    private func typing(_ doc: Document, _ view: EditorView, into fields: inout [String: Any]) {
        doc.buffer.setCaret(doc.tree.lineStart(containing: doc.tree.byteCount / 2) ?? 0)
        view.revealCaret()
        view.renderFrame()
        var times: [Double] = []
        for i in 0..<200 {
            let t0 = Perf.now()
            view.insertText(String(UnicodeScalar(UInt8(97 + i % 26))), replacementRange: NSRange(location: NSNotFound, length: 0))
            view.renderFrame()
            times.append(Perf.ms(Perf.now() - t0))
        }
        fields["keystrokeMs"] = Bench.stats(times)
        while doc.isDirty, doc.buffer.undo() {}
        view.renderFrame()
    }

    /// Literal search (PLAN 7): next match from the middle of the document (the "near the cursor" case), and the
    /// count of all matches, each on the current snapshot as the find bar runs it (single-threaded today).
    private func search(_ doc: Document, into fields: inout [String: Any]) {
        let tree = doc.tree
        let needle = doc.displayName.hasSuffix(".json") ? "日本語" : doc.displayName.hasSuffix(".js") ? "function" : "ERROR"
        let search = LiteralSearch(needle)
        var t0 = Perf.now()
        let next = search.next(in: tree, from: tree.byteCount / 2, wrap: false)
        fields["searchNextMs"] = Perf.ms(Perf.now() - t0)
        fields["searchNextDistance"] = next.map { $0.lowerBound - tree.byteCount / 2 } ?? -1
        t0 = Perf.now()
        fields["searchCount"] = search.count(in: tree) ?? -1
        fields["searchAllMs"] = Perf.ms(Perf.now() - t0)
        fields["searchNeedle"] = needle
    }

    /// Streaming the text to a file the way a save does (PLAN 3.2), into the container rather than over the
    /// fixture: encode in the document's encoding, write in ~1 MB batches, fsync.
    private func saveStream(_ doc: Document, into fields: inout [String: Any]) {
        guard let dir = Document.buffersDirectory() else { return }
        let path = dir.appendingPathComponent("bench-save.tmp").path
        let t0 = Perf.now()
        do {
            try DocumentIO.write(doc.tree, as: doc.encoding, toPath: path)
            fields["saveStreamMs"] = Perf.ms(Perf.now() - t0)
        } catch {
            fields["saveStreamError"] = String(describing: error)
        }
        unlink(path)
    }

    // MARK: Phase 4

    /// Power-editing measurements (PLAN 6, phase 4): 1,000 cursors typing, parallel literal and regex counts, a
    /// pathological pattern against the match limit with the main thread's longest stall, Replace All of "ERROR"
    /// (footprint sampled while it runs, one undo step, undo time), and scrolling with the minimap on.
    private func power(_ doc: Document, _ view: EditorView, then: @escaping ([String: Any]) -> Void) {
        var f: [String: Any] = ["file": doc.displayName]
        multiCursorTyping(doc, view, into: &f)
        let tree = doc.tree
        let literal = try! TextSearch("ERROR")!
        let regex = try! TextSearch(#"status=5\d\d ms=\d{3}"#, regex: true)!
        let patho = try! TextSearch(#"^(\S+\s?)*\d{20}$"#, regex: true)!
        Task { @MainActor in
            var t0 = Perf.now()
            f["literalCount"] = (try? await literal.count(in: tree)).flatMap { $0 } ?? -1
            f["literalCountMs"] = Perf.ms(Perf.now() - t0)
            t0 = Perf.now()
            f["regexPattern"] = #"status=5\d\d ms=\d{3}"#
            f["regexCount"] = (try? await regex.count(in: tree)).flatMap { $0 } ?? -1
            f["regexCountMs"] = Perf.ms(Perf.now() - t0)
            t0 = Perf.now()
            f["regexNextMs"] = { _ = try? regex.next(in: tree, from: tree.byteCount / 2); return Perf.ms(Perf.now() - t0) }()
            // Pathological pattern: the count runs off the main thread; a 5 ms timer records the longest gap.
            let stall = StallProbe()
            t0 = Perf.now()
            do {
                let n = try await patho.count(in: tree)
                f["pathologicalOutcome"] = n.map { "count \($0)" } ?? "cancelled"
            } catch {
                f["pathologicalOutcome"] = MainWindowController.message(error)
            }
            f["pathologicalMs"] = Perf.ms(Perf.now() - t0)
            f["pathologicalMainMaxGapMs"] = stall.stop()
            // Settled baseline first: the counts' transient buffers are returned within ~2 s.
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                self.replaceAll(doc, view, into: f) { f in self.minimapScroll(doc, view, into: f, then: then) }
            }
        }
    }

    /// 1,000 cursors at the starts of 1,000 lines in the middle; 100 keystrokes, one frame each, then undone.
    private func multiCursorTyping(_ doc: Document, _ view: EditorView, into f: inout [String: Any]) {
        let tree = doc.tree
        let first = tree.newlineCount / 2
        doc.buffer.setSelections((0..<1000).map { Selection(caret: tree.lineStart(first + $0)) }, primary: 0)
        view.revealCaret()
        view.selectionChanged()
        view.renderFrame()
        var times: [Double] = []
        for i in 0..<100 {
            let t0 = Perf.now()
            view.insertText(String(UnicodeScalar(UInt8(97 + i % 26))), replacementRange: NSRange(location: NSNotFound, length: 0))
            view.renderFrame()
            times.append(Perf.ms(Perf.now() - t0))
        }
        f["cursors"] = doc.buffer.selections.count
        f["multiCursorKeystrokeMs"] = Bench.stats(times)
        while doc.isDirty, doc.buffer.undo() {}
        doc.buffer.setCaret(0)
        view.selectionChanged()
        view.renderFrame()
    }

    /// Replace All "ERROR" -> "FAULT" through the document (streamed rewrite above 100k matches), then undo.
    private func replaceAll(_ doc: Document, _ view: EditorView, into fields: [String: Any],
                            then: @escaping ([String: Any]) -> Void) {
        var f = fields
        let search = try! TextSearch("ERROR")!
        let steps = doc.buffer.undoStack.count
        let before = MemoryStats.physFootprint()
        var peak = before
        let sampler = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { peak = max(peak, MemoryStats.physFootprint()) }
        }
        let t0 = Perf.now()
        doc.replaceAll(search, with: ReplacementTemplate(literal: "FAULT")) { result in
            sampler.invalidate()
            f["replaceAllMs"] = Perf.ms(Perf.now() - t0)
            switch result {
            case .success(let n)?: f["replaceAllCount"] = n
            case .failure(let e)?: f["replaceAllError"] = String(describing: e)
            case nil: f["replaceAllError"] = "cancelled"
            }
            f["replaceAllUndoSteps"] = doc.buffer.undoStack.count - steps
            f["replaceAllFootprintBeforeMB"] = Bench.mb(before)
            f["replaceAllFootprintPeakMB"] = Bench.mb(max(peak, MemoryStats.physFootprint()))
            view.textChanged()
            view.renderFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                f["replaceAllFootprintAfterMB"] = Bench.mb(MemoryStats.physFootprint())
                let t1 = Perf.now()
                let undone = doc.buffer.undo()
                view.textChanged()
                view.renderFrame()
                f["replaceAllUndoMs"] = Perf.ms(Perf.now() - t1)
                f["replaceAllUndoRestored"] = undone && !doc.isDirty
                then(f)
            }
        }
    }

    /// The same scripted scroll as without the minimap, from the top, and the settled footprint difference.
    private func minimapScroll(_ doc: Document, _ view: EditorView, into fields: [String: Any],
                               then: @escaping ([String: Any]) -> Void) {
        var f = fields
        view.scrollTo(offset: 0)
        view.renderFrame()
        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
            let off = MemoryStats.physFootprint()
            view.showMinimap = true
            view.renderFrame()
            view.runAutoScroll(dx: 0, dy: 60, frames: self.frames) { cpu, gpu in
                f["minimapFrames"] = cpu.count
                f["minimapCpuFrameMs"] = Bench.stats(cpu)
                DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                    f["minimapGpuFrameMs"] = Bench.stats(gpu.values)
                    f["minimapFootprintOffMB"] = Bench.mb(off)
                    f["minimapFootprintOnMB"] = Bench.mb(MemoryStats.physFootprint())
                    view.showMinimap = false
                    view.renderFrame()
                    then(f)
                }
            }
        }
    }

    private func waitForIndex(_ doc: Document, deadline: CFTimeInterval, then: @escaping () -> Void) {
        waitFor({ doc.tree.newlinesKnown }, deadline: deadline, then: then)
    }

    func waitFor(_ done: @escaping () -> Bool, deadline: CFTimeInterval, then: @escaping () -> Void) {
        if done() || Perf.now() > deadline { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitFor(done, deadline: deadline, then: then)
        }
    }

    private func finish() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
            // Idle first: the scripts stop the app once "allOpen" is out.
            self.measureIdle {
                Report.emit("allOpen", ["files": self.opened.map(\.displayName), "folders": self.foldersMeasured,
                                        "footprintMB": Bench.mb(MemoryStats.physFootprint())])
                if !CommandLine.arguments.contains("--bench-stay") { NSApp.terminate(nil) }
            }
        }
    }

    /// Idle (PLAN 7: 0% CPU, no frames encoded): with `--bench-idle S`, the process's CPU time and the frames
    /// encoded over S seconds without input, after everything above has settled.
    private func measureIdle(then: @escaping () -> Void) {
        guard let seconds = LaunchMode.value(of: "--bench-idle").flatMap(Double.init) else { return then() }
        let cpu0 = Bench.cpuSeconds(), frames0 = EditorView.framesEncoded, t0 = Perf.now()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            let elapsed = Perf.now() - t0
            Report.emit("idle", ["seconds": (elapsed * 10).rounded() / 10,
                                 "cpuPercent": ((Bench.cpuSeconds() - cpu0) / elapsed * 100 * 1000).rounded() / 1000,
                                 "framesEncoded": EditorView.framesEncoded - frames0])
            then()
        }
    }

    /// User + system CPU time of this process, in seconds.
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        let tv = { (t: timeval) in Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return tv(u.ru_utime) + tv(u.ru_stime)
    }

    // MARK: Helpers

    /// Tabs with a file, across every window (session and soak runs wait for all their files).
    var fileTabCount: Int { app.windows.controllers.reduce(0) { $0 + $1.tabs.filter { $0.url != nil }.count } }

    static let settle: TimeInterval = 3

    static func mb(_ bytes: Int) -> Double { (Double(bytes) / 1_048_576 * 10).rounded() / 10 }

    static func stats(_ v: [Double]) -> [String: Double] {
        guard !v.isEmpty else { return [:] }
        let s = v.sorted()
        func pct(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
        let r = { (x: Double) in (x * 1000).rounded() / 1000 }
        return ["mean": r(s.reduce(0, +) / Double(s.count)), "p50": r(pct(0.5)), "p95": r(pct(0.95)),
                "p99": r(pct(0.99)), "max": r(s.last!), "over8_3": Double(s.filter { $0 > 8.3 }.count)]
    }

    /// Process start converted to the CACurrentMediaTime clock (uptime-based).
    static func processStartUptime() -> CFTimeInterval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        let startWall = Double(start.tv_sec) + Double(start.tv_usec) / 1e6
        var now = timeval()
        gettimeofday(&now, nil)
        let nowWall = Double(now.tv_sec) + Double(now.tv_usec) / 1e6
        return Perf.now() - (nowWall - startWall)
    }
}

/// Longest gap between main-thread timer firings (5 ms period) while it runs: how long the UI could not respond.
@MainActor
final class StallProbe {
    private var timer: Timer?
    private var last = Perf.now()
    private var maxGap = 0.0

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.005, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Perf.now()
                self.maxGap = max(self.maxGap, now - self.last)
                self.last = now
            }
        }
    }

    func stop() -> Double {
        timer?.invalidate()
        maxGap = max(maxGap, Perf.now() - last)
        return Perf.ms(maxGap)
    }
}
