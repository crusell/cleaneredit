import AppKit
import EditorCore

/// Phase 6 highlighting measurements (PLAN 8 Phase 6 exit criterion: keystroke budget in a 10 MB source file),
/// driven by scripts/measure-highlight.sh. For a highlighted file, after the regular file measurements:
/// - full parse: the tree is dropped, the next frame starts a parse; wall time until it lands, the malloc bytes in
///   use the tree adds (freed malloc pages stay in the footprint, so a footprint difference would not show it), and
///   the footprint with the tree;
/// - typing at a human pace (one key every 30 ms, so background reparses land between keys as in real use): keystroke
///   to encoded frame, the frames that repaint when a reparse lands, and the incremental reparse times;
/// - a cold frame (highlight query for the visible lines) against a frame with cached highlights;
/// - scrolling with highlighting.
extension Bench {
    func measureHighlight(_ doc: Document, _ view: EditorView, then: @escaping ([String: Any]) -> Void) {
        guard let h = doc.highlighter else { return then([:]) }
        var f: [String: Any] = ["file": doc.displayName, "language": h.language.displayName, "bytes": doc.tree.byteCount]
        doc.dropHighlighting()
        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
            let usedWithout = mstats().bytes_used
            let t0 = Perf.now()
            view.renderFrame()
            self.waitFor({ h.hasTree && !h.isParsing }, deadline: Perf.now() + 120) {
                f["fullParseWallMs"] = Perf.ms(Perf.now() - t0)
                f["fullParseMs"] = h.lastParseMs
                view.renderFrame()
                DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                    f["footprintWithTreeMB"] = Bench.mb(MemoryStats.physFootprint())
                    f["treeMallocMB"] = Bench.mb(Int(mstats().bytes_used) - Int(usedWithout))
                    self.coldFrames(view, into: &f)
                    self.pacedTyping(doc, view, h, f) { f in
                        view.runAutoScroll(dx: 0, dy: 60, frames: 300) { cpu, _ in
                            var f = f
                            f["scrollCPUFrameMs"] = Bench.stats(cpu)
                            then(f)
                        }
                    }
                }
            }
        }
    }

    /// A frame that has to query the highlights of the visible lines against one that reuses them.
    private func coldFrames(_ view: EditorView, into f: inout [String: Any]) {
        var cold: [Double] = [], warm: [Double] = []
        for _ in 0..<50 {
            view.highlights = nil
            var t0 = Perf.now()
            view.renderFrame()
            cold.append(Perf.ms(Perf.now() - t0))
            t0 = Perf.now()
            view.renderFrame()
            warm.append(Perf.ms(Perf.now() - t0))
        }
        f["frameWithQueryMs"] = Bench.stats(cold)
        f["frameCachedMs"] = Bench.stats(warm)
    }

    /// 200 keys in the middle of the document, one every 30 ms; then undone.
    private func pacedTyping(_ doc: Document, _ view: EditorView, _ h: Highlighter, _ fields: [String: Any],
                             then: @escaping ([String: Any]) -> Void) {
        var f = fields
        doc.buffer.setCaret(doc.tree.lineStart(containing: doc.tree.byteCount / 2) ?? 0)
        view.revealCaret()
        view.renderFrame()
        var keys: [Double] = [], repaints: [Double] = [], reparses: [Double] = []
        let previous = doc.onHighlightUpdate
        doc.onHighlightUpdate = {
            reparses.append(h.lastParseMs)
            let t0 = Perf.now()
            previous?()
            view.renderFrame()           // the repaint the landed tree causes (normally on the next display pass)
            repaints.append(Perf.ms(Perf.now() - t0))
        }
        func key(_ i: Int) {
            guard i < 200 else {
                self.waitFor({ !h.isParsing }, deadline: Perf.now() + 30) {
                    doc.onHighlightUpdate = previous
                    f["keystrokeMs"] = Bench.stats(keys)
                    f["treeRepaintFrameMs"] = Bench.stats(repaints)
                    f["reparseMs"] = Bench.stats(reparses)
                    f["reparses"] = reparses.count
                    while doc.isDirty, doc.buffer.undo() {}
                    view.renderFrame()
                    then(f)
                }
                return
            }
            let t0 = Perf.now()
            let ch = i % 10 == 9 ? "\n" : String(UnicodeScalar(UInt8(97 + i % 26)))
            view.insertText(ch, replacementRange: NSRange(location: NSNotFound, length: 0))
            view.renderFrame()
            keys.append(Perf.ms(Perf.now() - t0))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { key(i + 1) }
        }
        key(0)
    }
}
