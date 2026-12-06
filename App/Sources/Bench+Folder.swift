import AppKit
import EditorCore

/// Phase 5 folder measurements (PLAN 7 folder budgets, PLAN 8 Phase 5 exit criterion), driven by
/// scripts/measure-folder.sh: a folder opened by Apple Event (sandbox grant as from Finder) is opened in the window;
/// reported: time to the top level shown in the sidebar, index walk time, footprint above the settled baseline,
/// quick-open ranking, external create/rename/delete latency, find in files.
extension Bench {
    func measureFolder(_ url: URL) {
        guard let wc = app.currentWindow else {
            Report.emit("folderFailed", ["folder": url.lastPathComponent])
            busy = false
            return next()
        }
        if let t = wc.findResultsTab, let i = wc.tabs.firstIndex(where: { $0 === t }) { wc.closeTab(at: i) }
        wc.closeFolder(nil)
        let before = MemoryStats.physFootprint()
        var fields: [String: Any] = ["folder": url.lastPathComponent, "footprintBeforeMB": Bench.mb(before)]
        let t0 = Perf.now()
        var shown = false
        wc.sidebar.onRootShown = { [weak wc] in
            guard !shown, let wc else { return }
            shown = true
            // Drawn: layout and display of the outline with the root's rows.
            wc.sidebar.layoutSubtreeIfNeeded()
            wc.sidebar.displayIfNeeded()
            fields["treeShownMs"] = Perf.ms(Perf.now() - t0)
            fields["topLevelRows"] = wc.sidebar.outline.numberOfRows
        }
        wc.openFolder(url)
        waitFor({ wc.folder?.index.isBuilt == true && wc.folder?.indexMs != nil && shown }, deadline: Perf.now() + 120) {
            guard let f = wc.folder else {
                Report.emit("folderFailed", ["folder": url.lastPathComponent])
                self.busy = false
                return self.next()
            }
            let list = f.index.snapshot
            fields["indexMs"] = f.indexMs ?? -1
            fields["indexedFiles"] = list.count
            fields["indexArenaKB"] = list.memoryBytes / 1024
            var ranks: [String: Double] = [:]
            for q in ["f", "file", "p3m4", "file09999render", "mod5part3fileswift", "zzzz"] {
                let s = Perf.now()
                _ = FuzzyPath.search(q, in: list)
                ranks[q] = Perf.ms(Perf.now() - s)
            }
            fields["quickOpenMs"] = ranks
            fields["footprintIndexedImmediateMB"] = Bench.mb(MemoryStats.physFootprint())
            let m = mstats()
            fields["mallocUsedMB"] = Bench.mb(m.bytes_used)
            fields["mallocFreeMB"] = Bench.mb(m.bytes_free)
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                let after = MemoryStats.physFootprint()
                fields["footprintIndexedMB"] = Bench.mb(after)
                fields["indexFootprintDeltaMB"] = Bench.mb(after - before)
                self.externalChanges(wc, f, runs: 5) { latencies in
                    fields["externalChangeMs"] = latencies
                    self.findInFiles(wc) { find in
                        fields["findInFiles"] = find
                        Report.emit("folder", fields)
                        self.foldersMeasured += 1
                        self.busy = false
                        self.next()
                    }
                }
            }
        }
    }

    /// Creates, renames and deletes a file in the folder root `runs` times; for each, the time until both the index
    /// and the sidebar show the change (polled every 2 ms).
    private func externalChanges(_ wc: MainWindowController, _ f: FolderController, runs: Int,
                                 done: @escaping ([String: [Double]]) -> Void) {
        var out: [String: [Double]] = ["create": [], "rename": [], "delete": []]
        func names() -> [String] { wc.sidebar.root?.children?.map(\.name) ?? [] }
        func has(_ n: String) -> Bool { f.index.snapshot.contains(Array(n.utf8)) && names().contains(n) }
        func gone(_ n: String) -> Bool { !f.index.snapshot.contains(Array(n.utf8)) && !names().contains(n) }
        func step(_ k: Int) {
            guard k < runs else { return done(out) }
            let a = "bench-external-\(k).txt", b = "bench-external-\(k)-renamed.txt"
            let ua = f.absoluteURL(a), ub = f.absoluteURL(b)
            var t = Perf.now()
            FileManager.default.createFile(atPath: ua.path, contents: Data("x\n".utf8))
            poll({ has(a) }) {
                out["create"]!.append(Perf.ms(Perf.now() - t))
                t = Perf.now()
                try? FileManager.default.moveItem(at: ua, to: ub)
                self.poll({ has(b) && gone(a) }) {
                    out["rename"]!.append(Perf.ms(Perf.now() - t))
                    t = Perf.now()
                    try? FileManager.default.removeItem(at: ub)
                    self.poll({ gone(b) }) {
                        out["delete"]!.append(Perf.ms(Perf.now() - t))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { step(k + 1) }
                    }
                }
            }
        }
        step(0)
    }

    private func poll(_ cond: @escaping () -> Bool, deadline: CFTimeInterval = Perf.now() + 5, then: @escaping () -> Void) {
        if cond() || Perf.now() > deadline { return then() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [weak self] in self?.poll(cond, deadline: deadline, then: then) }
    }

    /// Literal "needle" through the app's find-in-files path (results tab, streamed rows).
    private func findInFiles(_ wc: MainWindowController, done: @escaping ([String: Any]) -> Void) {
        wc.showFindInFiles(nil)
        guard let view = wc.findResultsTab?.findResults else { return done(["error": "no results tab"]) }
        view.findField.stringValue = "needle"
        view.onFinish = { s, ms in
            var r: [String: Any] = ["ms": ms, "files": s.filesSearched, "matches": s.matches, "filesMatched": s.filesMatched,
                                    "skippedBinary": s.skippedBinary, "limitReached": s.limitReached,
                                    "footprintImmediateMB": Bench.mb(MemoryStats.physFootprint())]
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                r["footprintMB"] = Bench.mb(MemoryStats.physFootprint())
                // What the results hold: close the results tab and settle again.
                if let t = wc.findResultsTab, let i = wc.tabs.firstIndex(where: { $0 === t }) { wc.closeTab(at: i) }
                DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                    r["footprintResultsClosedMB"] = Bench.mb(MemoryStats.physFootprint())
                    let m = mstats()
                    r["mallocUsedMB"] = Bench.mb(m.bytes_used)
                    r["mallocFreeMB"] = Bench.mb(m.bytes_free)
                    malloc_zone_pressure_relief(nil, 0)
                    r["footprintAfterReliefMB"] = Bench.mb(MemoryStats.physFootprint())
                    done(r)
                }
            }
        }
        wc.runFindInFiles(view)
    }
}
