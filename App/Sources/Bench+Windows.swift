import AppKit
import EditorCore

/// Phase 8 window measurements (PLAN 8 Phase 8 exit criterion: each extra empty window adds < 15 MB footprint),
/// driven by scripts/measure-windows.sh: after the first empty window, `--bench-windows N` opens N more, each with
/// an empty Untitled tab, and reports the settled footprint after each; then with all extra windows minimized
/// (drawables released, PLAN 3.13) and again after they are shown.
extension Bench {
    static var windowsToMeasure: Int? { LaunchMode.value(of: "--bench-windows").flatMap(Int.init) }

    func measureWindows(_ count: Int, then done: @escaping @MainActor () -> Void) {
        var samples: [Double] = [Bench.mb(MemoryStats.physFootprint())]
        var extra: [MainWindowController] = []
        func step() {
            guard extra.count < count else { return minimize() }
            self.app.newWindow(nil)
            if let wc = self.app.currentWindow { extra.append(wc) }
            if EditorView.renderOffscreen, let view = app.currentWindow?.editorView {
                view.layoutSubtreeIfNeeded()
                view.renderFrame()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                samples.append(Bench.mb(MemoryStats.physFootprint()))
                step()
            }
        }
        func minimize() {
            for wc in extra { wc.window?.miniaturize(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle + 1) {
                let minimized = Bench.mb(MemoryStats.physFootprint())
                let released = extra.filter { $0.editorView.isHiddenFromScreen }.count
                for wc in extra { wc.window?.deminiaturize(nil) }
                DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle + 1) {
                    let shown = Bench.mb(MemoryStats.physFootprint())
                    var deltas: [Double] = []
                    for k in 1..<samples.count { deltas.append(((samples[k] - samples[k - 1]) * 10).rounded() / 10) }
                    let total: Double = samples[samples.count - 1] - samples[0]
                    let mean: Double = deltas.isEmpty ? 0 : (total / Double(deltas.count) * 10).rounded() / 10
                    var pixels = ""
                    if let l = self.app.currentWindow?.editorView.layer {
                        pixels = "\(Int(l.bounds.width * l.contentsScale))x\(Int(l.bounds.height * l.contentsScale))"
                    }
                    let fields: [String: Any] = [
                        "footprintMB": samples, "perWindowMB": deltas, "maxPerWindowMB": deltas.max() ?? 0,
                        "meanPerWindowMB": mean, "minimizedFootprintMB": minimized, "minimizedReleased": released,
                        "shownAgainFootprintMB": shown, "windowPixels": pixels,
                        "renderTarget": EditorView.renderOffscreen ? "offscreen" : "layer",
                    ]
                    Report.emit("windows", fields)
                    self.windowsMeasured = true
                    done()
                }
            }
        }
        step()
    }
}
