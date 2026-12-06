import AppKit
import EditorCore

/// Phase 0 measurements (PLAN 7), driven by scripts/measure.sh: empty-window first frame and footprint, then for
/// each file opened by Apple Event: open to first presented frame, line index time, a scripted scroll with per-frame
/// CPU/GPU times, jump to end, footprint. Everything goes to stdout as JSON lines.
@MainActor
final class Bench {
    private unowned let app: AppDelegate
    private var queue: [URL] = []
    private var busy = false
    private var started = false
    private var opened: [Document] = []
    private let frames = Int(LaunchMode.value(of: "--frames") ?? "") ?? 600

    init(app: AppDelegate) {
        self.app = app
        // A locked screen is never composited: no display passes, no present timestamps. Measure offscreen then.
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        screenLocked = locked
        EditorView.renderOffscreen = locked || CommandLine.arguments.contains("--offscreen")
    }

    private let screenLocked: Bool

    func start() {
        started = true
        busy = true
        let t0 = Perf.now()
        Report.emit("config", ["screenLocked": screenLocked, "renderTarget": EditorView.renderOffscreen ? "offscreen" : "layer",
                               "frameMetric": EditorView.renderOffscreen ? "GPU completion" : "present",
                               "shaderLoadMs": Renderer.shared.map { _ in Renderer.shaderLoadMs } ?? -1,
                               "cores": ProcessInfoLite.activeCores])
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
                self?.busy = false
                self?.next()
            }
        }
        drawFirstFrameIfOffscreen(empty)
    }

    /// Offscreen runs get no display pass from AppKit, so the first frame is drawn directly.
    private func drawFirstFrameIfOffscreen(_ tab: Tab?) {
        guard EditorView.renderOffscreen, tab != nil, let view = app.mainWindow?.editorView else { return }
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
    }

    func enqueue(_ urls: [URL]) {
        queue.append(contentsOf: urls)
        next()
    }

    private func next() {
        guard started, !busy else { return }
        guard !queue.isEmpty else {
            if !opened.isEmpty { finish() }
            return
        }
        busy = true
        let url = queue.removeFirst()
        let t0 = Perf.now()
        let signpost = Perf.signposter.beginInterval("OpenToFirstPaint")
        var tabRef: Tab?
        tabRef = app.open(url) { [weak self] presented in
            Perf.signposter.endInterval("OpenToFirstPaint", signpost)
            guard let self, let doc = tabRef?.document, let view = self.app.mainWindow?.editorView else { return }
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
                        self.busy = false
                        self.next()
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

    private func waitForIndex(_ doc: Document, deadline: CFTimeInterval, then: @escaping () -> Void) {
        waitFor({ doc.tree.newlinesKnown }, deadline: deadline, then: then)
    }

    private func waitFor(_ done: @escaping () -> Bool, deadline: CFTimeInterval, then: @escaping () -> Void) {
        if done() || Perf.now() > deadline { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitFor(done, deadline: deadline, then: then)
        }
    }

    private func finish() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
            Report.emit("allOpen", ["files": self.opened.map(\.displayName),
                                    "footprintMB": Bench.mb(MemoryStats.physFootprint())])
            if !CommandLine.arguments.contains("--bench-stay") { NSApp.terminate(nil) }
        }
    }

    // MARK: Helpers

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
