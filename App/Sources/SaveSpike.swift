import AppKit
import EditorCore

/// Phase 1 sandbox check, driven by scripts/spikes.sh (`--spike-save`): a file outside the container arrives by
/// Apple Event (access to the file only, never its folder). The app saves it unchanged (must be byte-identical and
/// go through the atomic replace), saves an edit, undoes and saves again, then waits for the script to append to the
/// file without file coordination and reports whether the NSFilePresenter reloaded the clean document.
@MainActor
final class SaveSpike {
    private var results: [String: Any] = [:]
    private var doc: Document?

    func start() {
        results["sandboxed"] = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.finish(timedOut: true) }
    }

    func received(_ urls: [URL]) {
        guard doc == nil, let url = urls.first else { return }
        do {
            let original = try Data(contentsOf: url)
            let d = try Document(url: url)
            doc = d
            results["encoding"] = d.encoding.displayName
            results["lineEndings"] = d.newlineStyle.displayName
            let inodeBefore = Self.inode(url)
            try d.save()
            results["unchangedIdentical"] = (try Data(contentsOf: url)) == original
            results["atomicReplaceNewInode"] = Self.inode(url) != inodeBefore
            d.buffer.replace(0..<0, with: Array("edited ".utf8))
            try d.save()
            let edited = try Data(contentsOf: url)
            results["editSaved"] = edited.count > original.count
            d.buffer.undo()
            try d.save()
            results["restoredIdentical"] = (try Data(contentsOf: url)) == original
        } catch {
            results["error"] = "\(error)"
            return finish()
        }
        let before = doc!.tree.byteCount
        Report.emit("spikeSaveAwaiting", [:])
        poll(until: Perf.now() + 8, before: before)
    }

    private func poll(until deadline: CFTimeInterval, before: Int) {
        guard let doc else { return }
        if doc.tree.byteCount != before {
            results["externalReload"] = true
            results["dirtyAfterReload"] = doc.isDirty
            return finish()
        }
        if Perf.now() > deadline {
            results["externalReload"] = false
            return finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.poll(until: deadline, before: before) }
    }

    private var finished = false
    private func finish(timedOut: Bool = false) {
        guard !finished else { return }
        finished = true
        results["timedOut"] = timedOut
        doc?.close()
        Report.emit("spikeSave", results)
        NSApp.terminate(nil)
    }

    private static func inode(_ url: URL) -> UInt64 {
        var st = stat()
        return stat(url.path, &st) == 0 ? st.st_ino : 0
    }
}
