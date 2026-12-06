import AppKit
import EditorCore

/// Phase 7 Markdown preview measurements (PLAN 8 Phase 7 exit criterion: typing in a 1 MB Markdown file with the
/// preview on stays within the keystroke budget), driven by scripts/measure-markdown.sh. After the regular file and
/// highlight measurements (preview off):
/// - preview open to first rendered page, and the footprint with the preview;
/// - typing with the preview on: 100 keys every 30 ms (faster than the debounce: no render until a pause), then 100
///   keys every 150 ms (a render and a page update land between keys); keystroke to encoded frame, renders
///   (background time, main-thread hand-off), the longest main-thread stall;
/// - Return in a list item (list continuation) with the preview on;
/// - footprint after the preview is closed again.
extension Bench {
    func measureMarkdown(_ doc: Document, _ view: EditorView, then: @escaping ([String: Any]) -> Void) {
        guard let wc = app.currentWindow else { return then([:]) }
        var f: [String: Any] = ["file": doc.displayName, "bytes": doc.tree.byteCount]
        f["footprintPreviewOffMB"] = Bench.mb(MemoryStats.physFootprint())
        let t0 = Perf.now()
        wc.toggleMarkdownPreview(nil)
        guard let p = wc.preview else { return then(f) }
        waitFor({ p.renderCount > 0 && p.webView?.isLoading == false }, deadline: Perf.now() + 30) {
            f["previewOpenToPageMs"] = Perf.ms(Perf.now() - t0)
            f["firstRenderMs"] = p.lastRenderMs
            f["blocks"] = p.blocks.count
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                f["footprintPreviewOnMB"] = Bench.mb(MemoryStats.physFootprint())
                // The script samples WebKit's processes now (scripts/measure-markdown.sh).
                Report.emit("previewOpen", [:])
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    self.previewTyping(doc, view, p, f) { f in
                        var f = f
                        wc.closePreview()
                        DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                            f["footprintPreviewClosedMB"] = Bench.mb(MemoryStats.physFootprint())
                            then(f)
                        }
                    }
                }
            }
        }
    }

    private func previewTyping(_ doc: Document, _ view: EditorView, _ p: MarkdownPreview, _ fields: [String: Any],
                               then: @escaping ([String: Any]) -> Void) {
        var f = fields
        doc.buffer.setCaret(doc.tree.lineStart(containing: doc.tree.byteCount / 2) ?? 0)
        view.revealCaret()
        view.renderFrame()
        var fast: [Double] = [], paced: [Double] = [], renders: [Double] = [], handOffs: [Double] = []
        let previous = p.onUpdate
        p.onUpdate = {
            renders.append(p.lastRenderMs)
            handOffs.append(p.lastHandOffMs)
            previous?()
        }
        let probe = StallProbe()
        func key(_ i: Int) {
            guard i < 200 else {
                // Let the last render land.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    f["stallMaxMs"] = probe.stop()
                    f["keystrokeFastMs"] = Bench.stats(fast)
                    f["keystrokePacedMs"] = Bench.stats(paced)
                    f["keystrokeMs"] = Bench.stats(fast + paced)
                    f["renderMs"] = Bench.stats(renders)
                    f["handOffMs"] = Bench.stats(handOffs)
                    f["renders"] = renders.count
                    self.listReturn(doc, view, into: &f)
                    p.onUpdate = previous
                    while doc.isDirty, doc.buffer.undo() {}
                    view.resnapAnchor()             // the list Returns scrolled to the end, now undone
                    view.renderFrame()
                    then(f)
                }
                return
            }
            let t0 = Perf.now()
            let ch = i % 10 == 9 ? "\n" : String(UnicodeScalar(UInt8(97 + i % 26)))
            view.insertText(ch, replacementRange: NSRange(location: NSNotFound, length: 0))
            view.renderFrame()
            if i < 100 { fast.append(Perf.ms(Perf.now() - t0)) } else { paced.append(Perf.ms(Perf.now() - t0)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + (i < 100 ? 0.03 : 0.15)) { key(i + 1) }
        }
        key(0)
    }

    /// Return at the end of a list item: continuation and renumbering, to an encoded frame.
    private func listReturn(_ doc: Document, _ view: EditorView, into f: inout [String: Any]) {
        var times: [Double] = []
        for _ in 0..<20 {
            doc.buffer.setCaret(doc.tree.byteCount)
            view.insertText("\n1. item", replacementRange: NSRange(location: NSNotFound, length: 0))
            let t0 = Perf.now()
            view.insertNewline(nil)
            view.renderFrame()
            times.append(Perf.ms(Perf.now() - t0))
        }
        f["listReturnMs"] = Bench.stats(times)
    }
}
