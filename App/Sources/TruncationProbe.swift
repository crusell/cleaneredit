import AppKit
import EditorCore

/// Truncation safety check (PLAN 8 Phase 3 exit criterion), driven by scripts/truncate-test.sh. JSON lines on stdout.
///
/// `--truncate-probe [--no-clone]`: the script opens one large file by Apple Event. The probe types into it (so a
/// reload cannot replace the mapping), draws, reports "probeReady", and waits until the file on disk shrinks (the
/// script truncates it from another process). Then it reads the whole buffer every way the app does (draw at the
/// end and in between, jump, count matches of a literal, copy the last MB) and tries to save; it reports what
/// happened in "probeDone" and quits. Surviving all of it is the pass condition; the report says whether the
/// buffer lost bytes (`faults`) and whether the save was refused.
@MainActor
final class TruncationProbe {
    private unowned let app: AppDelegate
    private var started = false
    private var url: URL?
    private var size = 0

    init(app: AppDelegate) {
        self.app = app
        // As in Bench: a locked screen is never composited, so frames are drawn offscreen then.
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        EditorView.renderOffscreen = locked
    }

    func received(_ urls: [URL]) {
        guard !started, let url = urls.first else { return }
        started = true
        self.url = url
        app.open([url])
        guard let wc = app.currentWindow, let doc = wc.activeDocument else {
            Report.emit("probeDone", ["ok": false, "error": "open failed"])
            NSApp.terminate(nil)
            return
        }
        size = doc.tree.byteCount
        doc.buffer.setCaret(0)
        wc.editorView.insertText("probe ", replacementRange: NSRange(location: NSNotFound, length: 0))
        wc.editorView.renderFrame()
        Report.emit("probeReady", ["bytes": size, "cloned": doc.clonePath != nil, "uncloned": doc.isUncloned,
                                   "indexed": doc.tree.newlinesKnown])
        waitForTruncation(deadline: Perf.now() + 60)
    }

    private func waitForTruncation(deadline: CFTimeInterval) {
        guard let url else { return }
        let now = DiskStamp(path: url.path)?.size ?? 0
        if now < size || Perf.now() > deadline { return exercise(truncatedTo: now) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.waitForTruncation(deadline: deadline) }
    }

    private func exercise(truncatedTo newSize: Int) {
        guard let wc = app.currentWindow, let doc = wc.activeDocument else { return }
        let view = wc.editorView
        var fields: [String: Any] = ["truncatedTo": newSize]
        let tree = doc.tree
        for f in [1.0, 0.75, 0.5, 0.25, 0.9] {
            view.scrollTo(offset: Int(Double(tree.byteCount) * f))
            view.renderFrame()
        }
        view.moveToEndOfDocument(nil)
        view.renderFrame()
        fields["matches"] = LiteralSearch("ERROR").count(in: tree) ?? -1
        let tail = tree.copyBytes(max(0, tree.byteCount - (1 << 20))..<tree.byteCount)
        fields["tailZeros"] = tail.reduce(0) { $0 + ($1 == 0 ? 1 : 0) }
        // Wait for the line index if it was still running when the file went away.
        waitForIndex(doc, deadline: Perf.now() + 30) {
            fields["indexed"] = doc.tree.newlinesKnown
            fields["faults"] = doc.tree.original.faultCount
            fields["damaged"] = doc.isSourceDamaged
            fields["editable"] = doc.isEditable
            fields["conflict"] = doc.hasExternalConflict
            do {
                try doc.save()
                fields["save"] = "saved"
            } catch {
                fields["save"] = "refused: \(error.localizedDescription)"
            }
            fields["ok"] = true
            Report.emit("probeDone", fields)
            // A damaged buffer stays unsaved, and quitting without a session would ask to discard it: exit instead.
            exit(0)
        }
    }

    private func waitForIndex(_ doc: Document, deadline: CFTimeInterval, then: @escaping () -> Void) {
        if doc.tree.newlinesKnown || Perf.now() > deadline { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.waitForIndex(doc, deadline: deadline, then: then)
        }
    }
}
