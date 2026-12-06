import Foundation
import os
import QuartzCore

/// Signposts for Instruments (PLAN 7: os_signpost around open, first paint and scroll frames).
enum Perf {
    static let signposter = OSSignposter(subsystem: "org.cleaneredit.CleanerEdit", category: .pointsOfInterest)
    static let log = Logger(subsystem: "org.cleaneredit.CleanerEdit", category: "app")

    static func now() -> CFTimeInterval { CACurrentMediaTime() }
    static func ms(_ seconds: CFTimeInterval) -> Double { (seconds * 1000 * 1000).rounded() / 1000 }
}

/// Machine-readable results for scripts (bench and spikes): one JSON object per line on stdout.
enum Report {
    static func emit(_ event: String, _ fields: [String: Any]) {
        var obj = fields
        obj["event"] = event
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        print(line)
        fflush(stdout)
    }
}

/// How the app was launched. Normal use has no flags; scripts pass `--bench` or `--spike-*`.
enum LaunchMode: Equatable {
    case normal
    case bench
    case spikePrepare
    case spikeResolve
    case spikeSave
    /// Hot-exit harness (scripts/hotexit-harness.sh): scripted editing until killed, then verification of the restore.
    case hotExitDrive
    case hotExitVerify
    /// Truncation safety check (scripts/truncate-test.sh).
    case truncateProbe

    static let current: LaunchMode = {
        let args = CommandLine.arguments
        if args.contains("--hotexit-drive") { return .hotExitDrive }
        if args.contains("--hotexit-verify") { return .hotExitVerify }
        if args.contains("--bench") { return .bench }
        if args.contains("--truncate-probe") { return .truncateProbe }
        if args.contains("--spike-prepare") { return .spikePrepare }
        if args.contains("--spike-resolve") { return .spikeResolve }
        if args.contains("--spike-save") { return .spikeSave }
        return .normal
    }()

    /// Hosted unit tests run inside the app; they must neither restore nor overwrite the user's session.
    static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil

    /// Hot exit runs in normal use and in the harness, and in the bench modes that measure a restored session or
    /// soak with autosave on (Bench+Session.swift, Bench+Soak.swift; always under `--session-name`).
    var usesSession: Bool {
        guard !Self.isTesting else { return false }
        if self == .bench { return Self.benchUsesSession }
        return [.normal, .hotExitDrive, .hotExitVerify].contains(self)
    }

    static let benchUsesSession: Bool = {
        let args = CommandLine.arguments
        return value(of: "--session-name") != nil
            && ["--bench-session-make", "--bench-session-restore", "--soak"].contains(where: args.contains)
    }()

    static func value(of flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

/// Where session data lives (PLAN 4 Storage, 5 Layout): the container's Application Support/CleanerEdit.
/// `--session-name <n>` (harness) uses CleanerEdit-<n>, hosted unit tests use CleanerEdit-tests and the bench,
/// spike and probe modes CleanerEdit-tools, so none of them touches the user's session.
enum SessionPaths {
    static let root: URL? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        var name = "CleanerEdit"
        if let n = LaunchMode.value(of: "--session-name") { name += "-" + n } else if LaunchMode.isTesting { name += "-tests" }
        // Measurement and probe runs keep their clones apart: they delete leftover container files at launch,
        // which must never touch the files a real session's journal needs.
        else if !LaunchMode.current.usesSession { name += "-tools" }
        return support.appendingPathComponent(name, isDirectory: true)
    }()
}
