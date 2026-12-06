import AppKit
import EditorCore

/// Restored-session measurements (PLAN 7: cold start and footprint with 30 restored tabs, one active), driven by
/// scripts/measure-restore.sh in two kinds of launch, both with a named session (`--session-name`), never the
/// user's:
/// - `--bench-session-make N` (with `--session-reset`): the script opens N files by Apple Event; once N file tabs
///   exist the session is written and the app quits.
/// - `--bench-session-restore`: a normal restore of that session; reports process start to the first presented
///   frame, the tabs (loaded and not), and the settled footprint, then quits.
extension Bench {
    static let sessionMakeCount = LaunchMode.value(of: "--bench-session-make").flatMap(Int.init)
    static let sessionRestore = CommandLine.arguments.contains("--bench-session-restore")

    func makeSession(_ urls: [URL]) {
        app.open(urls)
        let fileTabs = app.windows.controllers.reduce(0) { $0 + $1.tabs.filter { $0.url != nil }.count }
        guard let n = Bench.sessionMakeCount, fileTabs >= n else { return }
        let ok = app.session?.flush(wait: true) ?? false
        Report.emit("sessionWritten", ["tabs": fileTabs, "ok": ok])
        NSApp.terminate(nil)
    }

    func measureRestore() {
        let tabs = app.windows.controllers.flatMap(\.tabs)
        guard !tabs.isEmpty else {
            Report.emit("restoreFailed", ["reason": "no restored tabs"])
            return NSApp.terminate(nil)
        }
        drawFirstFrameIfOffscreen(app.currentWindow?.activeTab)
        waitFor({ [weak self] in self?.app.firstFrameTime != nil }, deadline: Perf.now() + 10) { [weak self] in
            guard let self else { return }
            var fields: [String: Any] = ["tabs": tabs.count, "loadedTabs": tabs.filter(\.isLoaded).count,
                                         "windows": self.app.windows.controllers.count,
                                         "activeTab": self.app.currentWindow?.activeTab?.title ?? ""]
            if let t = self.app.firstFrameTime, let start = Bench.processStartUptime() {
                fields["processStartToPresentMs"] = Perf.ms(t - start)
            }
            fields["footprintImmediateMB"] = Bench.mb(MemoryStats.physFootprint())
            DispatchQueue.main.asyncAfter(deadline: .now() + Bench.settle) {
                fields["footprintMB"] = Bench.mb(MemoryStats.physFootprint())
                Report.emit("restore", fields)
                NSApp.terminate(nil)
            }
        }
    }
}
