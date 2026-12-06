import EditorCore
import Foundation

/// One tab in the session manifest (PLAN 5 Stored).
public struct TabRecord: Codable, Equatable, Sendable {
    public var id: String
    /// Display path of the file; nil for Untitled. Used when the bookmark no longer resolves.
    public var path: String?
    /// Security-scoped bookmark (PLAN 4 File access).
    public var bookmark: Data?
    public var encoding: String
    public var hasBOM: Bool
    public var isReadOnly: Bool
    public var isDirty: Bool
    public var isMissingOnDisk: Bool
    /// File name in `buffers/` of the text snapshot (untitled or dirty buffers only).
    public var snapshot: String?
    public var snapshotLength: Int?
    public var selectionAnchor: Int
    public var selectionHead: Int
    /// Byte offset of the top line, pixel offset into it, horizontal scroll.
    public var scrollAnchor: Int
    public var scrollY: Double
    public var scrollX: Double
    /// The on-disk file the buffer is based on (as of its last load or save).
    public var fingerprint: FileFingerprint?

    public init(id: String, path: String? = nil, bookmark: Data? = nil, encoding: String = "utf8", hasBOM: Bool = false,
                isReadOnly: Bool = false, isDirty: Bool = false, isMissingOnDisk: Bool = false, snapshot: String? = nil,
                snapshotLength: Int? = nil, selectionAnchor: Int = 0, selectionHead: Int = 0, scrollAnchor: Int = 0,
                scrollY: Double = 0, scrollX: Double = 0, fingerprint: FileFingerprint? = nil) {
        self.id = id
        self.path = path
        self.bookmark = bookmark
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.isReadOnly = isReadOnly
        self.isDirty = isDirty
        self.isMissingOnDisk = isMissingOnDisk
        self.snapshot = snapshot
        self.snapshotLength = snapshotLength
        self.selectionAnchor = selectionAnchor
        self.selectionHead = selectionHead
        self.scrollAnchor = scrollAnchor
        self.scrollY = scrollY
        self.scrollX = scrollX
        self.fingerprint = fingerprint
    }
}

/// The session manifest (PLAN 5): window frame, tabs in order, active tab.
public struct SessionManifest: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public var generation: UInt64
    /// `NSStringFromRect` of the window frame.
    public var windowFrame: String?
    public var activeTab: Int?
    public var tabs: [TabRecord]

    public init(generation: UInt64 = 0, windowFrame: String? = nil, activeTab: Int? = nil, tabs: [TabRecord] = []) {
        self.generation = generation
        self.windowFrame = windowFrame
        self.activeTab = activeTab
        self.tabs = tabs
    }

    public var snapshotNames: Set<String> { Set(tabs.compactMap(\.snapshot)) }
}

public enum SessionStoreError: Error, Equatable {
    case system(Int32)
    case encoding
}

/// The session directory (PLAN 5 Layout):
///
///     session.plist        manifest (binary plist envelope: schema version, checksum, payload)
///     session.plist.bak    previous generation
///     buffers/<id>.<rev>.txt   snapshot of an untitled or dirty buffer (plain UTF-8)
///     buffers/orphaned/    snapshots no manifest references, kept 7 days for Recover…
///
/// Crash safety: every file is written to a temporary name, fsynced and renamed; snapshots before the manifest,
/// so a manifest never references content that is not on disk. Not thread-safe: one writer queue owns it.
public final class SessionStore: @unchecked Sendable {
    public let directory: URL
    public let buffers: URL
    public let orphaned: URL
    public var manifestURL: URL { directory.appendingPathComponent("session.plist") }
    public var backupURL: URL { directory.appendingPathComponent("session.plist.bak") }

    public static let orphanLifetime: TimeInterval = 7 * 24 * 3600

    /// The last committed generation: written as `.bak` before the next one replaces the manifest.
    private var previous: (data: Data, refs: Set<String>)?

    public init(directory: URL) throws {
        self.directory = directory
        buffers = directory.appendingPathComponent("buffers", isDirectory: true)
        orphaned = buffers.appendingPathComponent("orphaned", isDirectory: true)
        try FileManager.default.createDirectory(at: orphaned, withIntermediateDirectories: true)
    }

    public static func snapshotName(tab: String, revision: UInt64) -> String { "\(tab).\(revision).txt" }

    public func snapshotPath(_ name: String) -> String { buffers.appendingPathComponent(name).path }

    // MARK: Loading

    public struct Loaded: Sendable {
        public let manifest: SessionManifest
        public let fromBackup: Bool
    }

    /// Reads the manifest, falling back to `.bak` when it is missing, corrupt or references a snapshot that is
    /// not on disk. Then tidies `buffers/`: snapshots the chosen manifest does not reference go to `orphaned/`
    /// (a crash between a snapshot and its manifest leaves newer text there), except older generations' snapshots
    /// superseded by a valid manifest, which are deleted. Orphans older than 7 days are removed.
    public func load(now: Date = Date()) -> Loaded? {
        removeTemporaryFiles()
        let current = (try? Data(contentsOf: manifestURL)).flatMap { d in Self.decode(d).map { (d, $0) } }
        let backup = (try? Data(contentsOf: backupURL)).flatMap { d in Self.decode(d).map { (d, $0) } }
        var chosen: (Data, SessionManifest)?
        var fromBackup = false
        if let c = current, isComplete(c.1) {
            chosen = c
        } else if let b = backup, isComplete(b.1) {
            chosen = b
            fromBackup = true
        }
        let keep = chosen?.1.snapshotNames ?? []
        let superseded = fromBackup ? [] : (backup?.1.snapshotNames ?? []).subtracting(keep)
        for name in snapshotFiles(in: buffers) where !keep.contains(name) {
            let url = buffers.appendingPathComponent(name)
            if superseded.contains(name) {
                try? FileManager.default.removeItem(at: url)
            } else {
                // Generations restart from the last committed manifest after a crash, so an earlier orphan may
                // have the same name; it must not be overwritten.
                var dst = orphaned.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: dst.path) {
                    dst = orphaned.appendingPathComponent("\(name.dropLast(4)).\(UUID().uuidString).txt")
                }
                if rename(url.path, dst.path) == 0 {
                    // The 7 days count from when it became an orphan.
                    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dst.path)
                }
            }
        }
        purgeOrphans(now: now)
        guard let (data, manifest) = chosen else { return nil }
        previous = (data, manifest.snapshotNames)
        return Loaded(manifest: manifest, fromBackup: fromBackup)
    }

    /// Every referenced snapshot exists with the recorded length.
    func isComplete(_ m: SessionManifest) -> Bool {
        for t in m.tabs {
            guard let name = t.snapshot else { continue }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: snapshotPath(name)),
                  let size = attrs[.size] as? Int, t.snapshotLength == nil || size == t.snapshotLength else { return false }
        }
        return true
    }

    private func snapshotFiles(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".txt") }
    }

    private func removeTemporaryFiles() {
        for dir in [directory, buffers] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".tmp") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }

    // MARK: Writing

    /// Writes `tree` as `buffers/<name>` (temp name, fsync, rename). The bytes are the buffer's UTF-8 text.
    public func writeSnapshot(_ tree: PieceTree, name: String) throws {
        let dst = snapshotPath(name)
        let tmp = dst + ".tmp"
        do { try DocumentIO.write(tree, as: .utf8, toPath: tmp) } catch {
            if case .system(let e) = error { throw SessionStoreError.system(e.code) }
            throw SessionStoreError.encoding
        }
        guard rename(tmp, dst) == 0 else {
            let e = errno
            unlink(tmp)
            throw SessionStoreError.system(e)
        }
    }

    /// Commits `manifest` as the new generation: the previous one becomes `.bak`, then the manifest is replaced
    /// atomically. Snapshots referenced by neither generation are deleted afterwards.
    public func commit(_ manifest: SessionManifest) throws {
        let data = try Self.encode(manifest)
        if let previous { try Self.writeDurably(previous.data, to: backupURL) }
        try Self.writeDurably(data, to: manifestURL)
        let refs = manifest.snapshotNames
        let keep = refs.union(previous?.refs ?? [])
        for name in snapshotFiles(in: buffers) where !keep.contains(name) {
            unlink(snapshotPath(name))
        }
        previous = (data, refs)
    }

    /// Temp file, write, fsync, rename, fsync the directory (so the rename survives power loss).
    static func writeDurably(_ data: Data, to url: URL) throws {
        let tmp = url.path + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SessionStoreError.system(errno) }
        let ok = data.withUnsafeBytes { p -> Bool in
            var done = 0
            while done < p.count {
                let n = write(fd, p.baseAddress! + done, p.count - done)
                if n < 0 { if errno == EINTR { continue }; return false }
                done += n
            }
            return fsync(fd) == 0
        }
        let e = errno
        close(fd)
        guard ok, rename(tmp, url.path) == 0 else {
            unlink(tmp)
            throw SessionStoreError.system(ok ? errno : e)
        }
        let dfd = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        if dfd >= 0 { fsync(dfd); close(dfd) }
    }

    // MARK: Encoding

    static func encode(_ m: SessionManifest) throws -> Data {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        let payload = try enc.encode(m)
        let envelope: [String: Any] = ["schema": SessionManifest.schemaVersion,
                                       "checksum": String(FNV1a.hash(payload), radix: 16),
                                       "payload": payload]
        return try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
    }

    /// Nil if the data is not a manifest of this schema or the checksum does not match.
    static func decode(_ data: Data) -> SessionManifest? {
        guard let env = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              env["schema"] as? Int == SessionManifest.schemaVersion,
              let payload = env["payload"] as? Data,
              env["checksum"] as? String == String(FNV1a.hash(payload), radix: 16) else { return nil }
        return try? PropertyListDecoder().decode(SessionManifest.self, from: payload)
    }

    // MARK: Orphans (Recover…)

    /// Orphaned snapshots, newest first.
    public func orphans() -> [URL] {
        orphanDates().sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.map(\.url)
    }

    /// Cheap check for menu validation: one directory listing, no stat or sort.
    public var hasOrphans: Bool { !snapshotFiles(in: orphaned).isEmpty }

    private func orphanDates() -> [(url: URL, date: Date?)] {
        snapshotFiles(in: orphaned).map { name in
            let u = orphaned.appendingPathComponent(name)
            return (u, (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        }
    }

    public func removeOrphans(_ urls: [URL]) {
        for u in urls where u.deletingLastPathComponent().standardizedFileURL == orphaned.standardizedFileURL {
            try? FileManager.default.removeItem(at: u)
        }
    }

    func purgeOrphans(now: Date) {
        for (u, d) in orphanDates() where now.timeIntervalSince(d ?? now) > Self.orphanLifetime {
            try? FileManager.default.removeItem(at: u)
        }
    }
}
