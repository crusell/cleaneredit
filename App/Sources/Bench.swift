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
    private var opened: [EditorWindowController] = []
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
                               "shaderCompileMs": Renderer.shared.map { _ in Renderer.shaderCompileMs } ?? -1,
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
    private func drawFirstFrameIfOffscreen(_ wc: EditorWindowController?) {
        guard EditorView.renderOffscreen, let view = wc?.editorView else { return }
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
        var wcRef: EditorWindowController?
        wcRef = app.open(url) { [weak self] presented in
            Perf.signposter.endInterval("OpenToFirstPaint", signpost)
            guard let self, let wc = wcRef else { return }
            self.measure(wc, firstPaintMs: Perf.ms(presented - t0))
        }
        drawFirstFrameIfOffscreen(wcRef)
        if wcRef == nil {
            Report.emit("openFailed", ["file": url.lastPathComponent])
            busy = false
            next()
        }
    }

    private func measure(_ wc: EditorWindowController, firstPaintMs: Double) {
        opened.append(wc)
        let doc = wc.doc
        let view = wc.editorView
        var fields: [String: Any] = ["file": doc.displayName, "bytes": doc.tree.byteCount, "firstPaintMs": firstPaintMs,
                                     "cloned": doc.clonePath != nil, "pieces": doc.tree.pieceCount,
                                     "documentOpenMs": doc.openMs, "firstFrameCPUMs": view.lastFrameCPUms]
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

    private func waitForIndex(_ doc: Document, deadline: CFTimeInterval, then: @escaping () -> Void) {
        if doc.tree.newlinesKnown || Perf.now() > deadline { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitForIndex(doc, deadline: deadline, then: then)
        }
    }

    private func finish() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
            Report.emit("allOpen", ["files": self.opened.map(\.doc.displayName),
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
