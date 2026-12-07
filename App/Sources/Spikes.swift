import AppKit
import EditorCore
import Security
import Sparkle

/// Phase 0 sandbox spikes, driven by scripts/spikes.sh. Results are JSON lines on stdout.
///
/// `--spike-prepare` (files arrive by Apple Event, which grants sandbox access like Finder "Open With"):
///   bookmark creation for a file and a folder, APFS clone into the container, PCRE2 JIT, Sparkle appcast check.
/// `--spike-resolve` (fresh launch, no Apple Event): direct access must fail, bookmark resolution must restore it.
@MainActor
final class SpikeRunner {
    private let mode: LaunchMode
    private var results: [String: Any] = [:]
    private var sparkle: SparkleSpike?

    init(mode: LaunchMode) { self.mode = mode }

    private static var storeURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("CleanerEdit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spike-bookmarks.plist")
    }

    func start() {
        results["sandboxed"] = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        results["hardenedRuntime"] = Self.hasHardenedRuntime()
        results["container"] = NSHomeDirectory()
        switch mode {
        case .spikeResolve:
            resolveBookmarks()
            finish()
        default:
            runJIT()
            // Wait for the file and folder Apple Events (and Sparkle), then report.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finish(timedOut: true) }
            if let feed = LaunchMode.value(of: "--sparkle-feed") {
                sparkle = SparkleSpike(feed: feed) { [weak self] r in
                    self?.results["sparkle"] = r
                    self?.finishIfComplete()
                }
                sparkle?.run()
            }
        }
    }

    func received(_ urls: [URL]) {
        guard mode == .spikePrepare else { return }
        var store = (NSDictionary(contentsOf: Self.storeURL) as? [String: Data]) ?? [:]
        for url in urls {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            var r: [String: Any] = ["path": url.path, isDir ? "listable" : "readable": canRead(url.path)]
            if !isDir { r["clone"] = cloneSpike(url) }
            do {
                let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                store[url.path] = data
                r["bookmarkCreated"] = true
                r["bookmarkBytes"] = data.count
            } catch {
                r["bookmarkCreated"] = false
                r["bookmarkError"] = "\(error)"
            }
            results[isDir ? "folder" : "file"] = r
        }
        (store as NSDictionary).write(to: Self.storeURL, atomically: true)
        finishIfComplete()
    }

    private func finishIfComplete() {
        let wantSparkle = LaunchMode.value(of: "--sparkle-feed") != nil
        if results["file"] != nil, results["folder"] != nil, !wantSparkle || results["sparkle"] != nil { finish() }
    }

    private var finished = false
    private func finish(timedOut: Bool = false) {
        guard !finished else { return }
        finished = true
        results["timedOut"] = timedOut
        Report.emit(mode == .spikeResolve ? "spikeResolve" : "spikePrepare", results)
        NSApp.terminate(nil)
    }

    // MARK: Individual spikes

    /// Clone a user-selected file into the container (PLAN 4 Storage: "verified in Phase 0").
    private func cloneSpike(_ url: URL) -> [String: Any] {
        guard let dir = Document.buffersDirectory() else { return ["ok": false, "error": "no container dir"] }
        let dst = dir.appendingPathComponent("spike-\(UUID().uuidString).orig").path
        defer { unlink(dst) }
        let t0 = Perf.now()
        do {
            try FileClone.clone(url.path, to: dst)
        } catch {
            return ["ok": false, "errno": error.code]
        }
        let ms = Perf.ms(Perf.now() - t0)
        // Device ids, not statfs: statfs is a disk-space required-reason API (PrivacyInfo.xcprivacy).
        var a = stat(), b = stat()
        let sameVolume = stat(url.path, &a) == 0 && stat(dst, &b) == 0 && a.st_dev == b.st_dev
        let srcHead = try? FileHandle(forReadingFrom: url).read(upToCount: 4096)
        let dstHead = try? FileHandle(forReadingFrom: URL(fileURLWithPath: dst)).read(upToCount: 4096)
        let size = { (p: String) in (try? FileManager.default.attributesOfItem(atPath: p)[.size] as? Int) ?? -1 }
        return ["ok": srcHead == dstHead && size(url.path) == size(dst), "ms": ms, "sameVolume": sameVolume,
                "bytes": size(dst)]
    }

    private func resolveBookmarks() {
        guard let store = NSDictionary(contentsOf: Self.storeURL) as? [String: Data], !store.isEmpty else {
            results["error"] = "no stored bookmarks; run --spike-prepare first"
            return
        }
        var out: [[String: Any]] = []
        for (path, data) in store.sorted(by: { $0.key < $1.key }) {
            var r: [String: Any] = ["path": path]
            // Negative control: without the bookmark the sandbox must deny access.
            r["directAccessDenied"] = !canRead(path)
            var stale = false
            do {
                let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                                  bookmarkDataIsStale: &stale)
                let started = url.startAccessingSecurityScopedResource()
                r["started"] = started
                r["readableAfterResolve"] = canRead(url.path)
                r["stale"] = stale
                if started { url.stopAccessingSecurityScopedResource() }
                r["deniedAgainAfterStop"] = !canRead(path)
            } catch {
                r["resolveError"] = "\(error)"
            }
            out.append(r)
        }
        results["bookmarks"] = out
    }

    private func canRead(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
        if isDir.boolValue { return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil }
        return (try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)).read(upToCount: 16)) != nil
    }

    /// PCRE2 JIT under hardened runtime + sandbox (needs com.apple.security.cs.allow-jit).
    private func runJIT() {
        var r: [String: Any] = ["available": PCRE2Regex.jitAvailable]
        do {
            let re = try PCRE2Regex(#"(\d{4})-(\d{2})-(\d{2})T\d{2}:\d{2}"#)
            r["jitCompiled"] = re.isJIT
            let line = Array("2026-12-06T10:00 INFO request ok\n".utf8)
            let blob = [UInt8]((0..<(16 << 20) / line.count).flatMap { _ in line })
            let t0 = Perf.now()
            let n = try blob.withUnsafeBytes { try re.countMatches(in: $0) }
            r["matches16MB"] = n
            r["ms16MB"] = Perf.ms(Perf.now() - t0)
        } catch {
            r["error"] = "\(error)"
        }
        results["pcre2"] = r
    }

    private static func hasHardenedRuntime() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSDynamicInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let flags = dict[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return flags & SecCodeSignatureFlags.runtime.rawValue != 0
    }
}

/// Sparkle 2 check against a local test appcast. No UI: `checkForUpdateInformation` only reports.
@MainActor
final class SparkleSpike: NSObject, SPUUpdaterDelegate {
    nonisolated let feed: String
    private let done: ([String: Any]) -> Void
    private var updater: SPUUpdater?
    private var result: [String: Any] = [:]

    init(feed: String, done: @escaping ([String: Any]) -> Void) {
        self.feed = feed
        self.done = done
    }

    func run() {
        let driver = SPUStandardUserDriver(hostBundle: .main, delegate: nil)
        let u = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        updater = u
        do {
            try u.start()
            result["started"] = true
            u.checkForUpdateInformation()
        } catch {
            result["started"] = false
            result["error"] = "\(error)"
            done(result)
        }
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? { feed }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        MainActor.assumeIsolated { result["foundUpdate"] = version }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let e = "\(error)"
        MainActor.assumeIsolated { result["noUpdate"] = e }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let e = error.map { "\($0)" }
        MainActor.assumeIsolated {
            if let e { result["cycleError"] = e }
            result["ok"] = result["foundUpdate"] != nil
            done(result)
        }
    }
}
