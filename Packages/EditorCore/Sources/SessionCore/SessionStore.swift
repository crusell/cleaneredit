import CoreGraphics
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
    /// Large-tier storage of an untitled or dirty buffer (PLAN 5), instead of `snapshot`.
    public var journal: JournalRecord?

    public init(id: String, path: String? = nil, bookmark: Data? = nil, encoding: String = "utf8", hasBOM: Bool = false,
                isReadOnly: Bool = false, isDirty: Bool = false, isMissingOnDisk: Bool = false, snapshot: String? = nil,
                snapshotLength: Int? = nil, selectionAnchor: Int = 0, selectionHead: Int = 0, scrollAnchor: Int = 0,
                scrollY: Double = 0, scrollX: Double = 0, fingerprint: FileFingerprint? = nil,
                journal: JournalRecord? = nil) {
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
        self.journal = journal
    }
}

/// One window in the session manifest (PLAN 3.13, 5 Stored): frame, screen, full screen, tabs in order, active
/// tab, and the window's folder (PLAN 3.11).
public struct WindowRecord: Codable, Equatable, Sendable {
    /// `NSStringFromRect` of the window frame; in full screen, the frame it returns to.
    public var frame: String?
    /// The screen the window was on, so it can return there if the screens were rearranged.
    public var screen: ScreenRecord?
    public var isFullScreen: Bool
    public var activeTab: Int?
    public var tabs: [TabRecord]
    /// The open folder: display path and security-scoped bookmark (PLAN 4 File access).
    public var folderPath: String?
    public var folderBookmark: Data?
    public var sidebarWidth: Double?
    public var sidebarHidden: Bool?

    public init(frame: String? = nil, screen: ScreenRecord? = nil, isFullScreen: Bool = false, activeTab: Int? = nil,
                tabs: [TabRecord] = [], folderPath: String? = nil, folderBookmark: Data? = nil,
                sidebarWidth: Double? = nil, sidebarHidden: Bool? = nil) {
        self.frame = frame
        self.screen = screen
        self.isFullScreen = isFullScreen
        self.activeTab = activeTab
        self.tabs = tabs
        self.folderPath = folderPath
        self.folderBookmark = folderBookmark
        self.sidebarWidth = sidebarWidth
        self.sidebarHidden = sidebarHidden
    }
}

/// A display: its `CGDirectDisplayID` and (visible) frame when the session was written.
public struct ScreenRecord: Codable, Equatable, Sendable {
    public var displayID: UInt32
    public var frame: String

    public init(displayID: UInt32, frame: String) {
        self.displayID = displayID
        self.frame = frame
    }
}

/// Where a restored window goes (PLAN 3.13): back on its own screen at the same place relative to it (screens
/// may have been rearranged), else where it was if that is still on a screen, else nil (default placement).
public enum WindowPlacement {
    public static func frame(_ frame: CGRect, on saved: ScreenRecord?, screens: [(id: UInt32, frame: CGRect)]) -> CGRect? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        if let saved, let screen = screens.first(where: { $0.id == saved.displayID })?.frame {
            let old = NSRectFromString(saved.frame)
            var r = frame
            r.origin.x += screen.minX - old.minX
            r.origin.y += screen.minY - old.minY
            r.size.width = min(r.width, screen.width)
            r.size.height = min(r.height, screen.height)
            // Keep it on that screen (a smaller screen now has the same ID, e.g. another resolution).
            r.origin.x = min(max(r.minX, screen.minX), screen.maxX - r.width)
            r.origin.y = min(max(r.minY, screen.minY), screen.maxY - r.height)
            return r
        }
        return screens.contains { $0.frame.intersects(frame) } ? frame : nil
    }
}

/// The session manifest (PLAN 5): every window (PLAN 3.13), front to back.
/// Schema 2; a schema 1 manifest (one window, before Phase 8) is read as one window.
public struct SessionManifest: Codable, Equatable, Sendable {
    public static let schemaVersion = 2

    public var generation: UInt64
    /// Front to back.
    public var windows: [WindowRecord]

    public init(generation: UInt64 = 0, windows: [WindowRecord] = []) {
        self.generation = generation
        self.windows = windows
    }

    /// A one-window manifest.
    public init(generation: UInt64 = 0, windowFrame: String? = nil, activeTab: Int? = nil, tabs: [TabRecord],
                folderPath: String? = nil, folderBookmark: Data? = nil, sidebarWidth: Double? = nil, sidebarHidden: Bool? = nil) {
        self.init(generation: generation, windows: [
            WindowRecord(frame: windowFrame, activeTab: activeTab, tabs: tabs, folderPath: folderPath,
                         folderBookmark: folderBookmark, sidebarWidth: sidebarWidth, sidebarHidden: sidebarHidden),
        ])
    }

    /// Every tab of every window.
    public var tabs: [TabRecord] { windows.flatMap(\.tabs) }
    public var snapshotNames: Set<String> { Set(tabs.compactMap(\.snapshot)) }
    /// Every file in `buffers/` this manifest needs: text snapshots and large-tier journal files.
    public var referencedFiles: Set<String> { snapshotNames.union(tabs.flatMap { $0.journal?.files ?? [] }) }
}

/// Schema 1 (Phases 2–7): one window's fields at the top level.
struct SessionManifestV1: Codable {
    var generation: UInt64
    var windowFrame: String?
    var activeTab: Int?
    var tabs: [TabRecord]
    var folderPath: String?
    var folderBookmark: Data?
    var sidebarWidth: Double?
    var sidebarHidden: Bool?

    var upgraded: SessionManifest {
        SessionManifest(generation: generation, windowFrame: windowFrame, activeTab: activeTab, tabs: tabs,
                        folderPath: folderPath, folderBookmark: folderBookmark, sidebarWidth: sidebarWidth,
                        sidebarHidden: sidebarHidden)
    }
}

public enum SessionStoreError: Error, Equatable {
    case system(Int32)
    case encoding
}

/// The session directory (PLAN 5 Layout):
///
///     session.plist        manifest (binary plist envelope: schema version, checksum, payload)
///     session.plist.bak    previous generation
///     buffers/<id>.<rev>.txt   snapshot of a small untitled or dirty buffer (plain UTF-8)
///     buffers/<id>.<rev>.pieces  piece list of a large one (PLAN 5 large tier, `PieceList`)
///     buffers/*.orig, *.utf8   originals of large buffers: APFS clones, transcoded text, small originals
///     buffers/*.add        append-only add buffers of large buffers
///     buffers/orphaned/    snapshots no manifest references, kept 7 days for Recover…
///
/// The app also keeps the clones, transcoded copies and add buffers of open documents in `buffers/`; the store
/// deletes those no manifest references at load (before any document opens) and those the app retires once
/// neither generation references them (`commit(_:retiring:)`).
///
/// Crash safety: every file is written to a temporary name, fsynced and renamed; snapshots before the manifest,
/// so a manifest never references content that is not on disk. Not thread-safe: one writer queue owns it.
public final class SessionStore: @unchecked Sendable {
    public let directory: URL
    public let buffers: URL
    public let orphaned: URL
    public var manifestURL: URL { SessionStoreFiles(directory: directory).manifest }
    public var backupURL: URL { SessionStoreFiles(directory: directory).backup }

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
    public static func piecesName(tab: String, revision: UInt64) -> String { "\(tab).\(revision).pieces" }

    /// Extensions of large-tier data files (store and app); `.pieces` files belong to the store alone.
    public static let largeFileExtensions: Set<String> = ["orig", "utf8", "add"]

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
        let early = Self.takePrefetch(for: directory)
        let current = early.map(\.current) ?? Self.read(manifestURL)
        let backup = early.map(\.backup) ?? Self.read(backupURL)
        var chosen: (Data, SessionManifest)?
        var fromBackup = false
        if let c = current, isComplete(c.1) {
            chosen = c
        } else if let b = backup, isComplete(b.1) {
            chosen = b
            fromBackup = true
        }
        // Every referenced file: a journal's original can be a `.txt` snapshot (a restored small buffer grown large).
        let keep = chosen?.1.referencedFiles ?? []
        let superseded = fromBackup ? [] : (backup?.1.referencedFiles ?? []).subtracting(keep)
        // Large-tier files: no document is open yet, so whatever neither generation references is left over.
        let keepLarge = (chosen?.1.referencedFiles ?? []).union(backup?.1.referencedFiles ?? [])
        for name in largeTierFiles() where !keepLarge.contains(name) {
            try? FileManager.default.removeItem(at: buffers.appendingPathComponent(name))
        }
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
        previous = (data, manifest.referencedFiles)
        return Loaded(manifest: manifest, fromBackup: fromBackup)
    }

    /// Every referenced snapshot exists with the recorded length, and every journal's files exist and are long
    /// enough.
    func isComplete(_ m: SessionManifest) -> Bool {
        func size(_ name: String) -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: snapshotPath(name)))?[.size] as? Int
        }
        for t in m.tabs {
            if let name = t.snapshot {
                guard let n = size(name), t.snapshotLength == nil || n == t.snapshotLength else { return false }
            }
            if let j = t.journal {
                guard size(j.pieces) != nil, let a = size(j.add), a >= j.addLength else { return false }
                if let o = j.original { guard size(o) == j.originalLength else { return false } }
            }
        }
        return true
    }

    /// `.pieces` and large-tier data files in `buffers/`.
    private func largeTierFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: buffers.path)) ?? []).filter {
            let ext = ($0 as NSString).pathExtension
            return ext == "pieces" || Self.largeFileExtensions.contains(ext)
        }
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
    /// atomically. Snapshots and piece lists referenced by neither generation are deleted afterwards, and so are
    /// the `retiring` files (large-tier files the app no longer uses) that neither generation references; those
    /// are returned. The others stay retiring until a later commit.
    @discardableResult
    public func commit(_ manifest: SessionManifest, retiring: Set<String> = []) throws -> Set<String> {
        let data = try Self.encode(manifest)
        if let previous { try Self.writeDurably(previous.data, to: backupURL) }
        try Self.writeDurably(data, to: manifestURL)
        let refs = manifest.referencedFiles
        let keep = refs.union(previous?.refs ?? [])
        let files = (try? FileManager.default.contentsOfDirectory(atPath: buffers.path)) ?? []
        for name in files where (name.hasSuffix(".txt") || name.hasSuffix(".pieces")) && !keep.contains(name) {
            unlink(snapshotPath(name))
        }
        var deleted: Set<String> = []
        for name in retiring where !keep.contains(name) {
            if unlink(snapshotPath(name)) == 0 || errno == ENOENT { deleted.insert(name) }
        }
        previous = (data, refs)
        return deleted
    }

    // MARK: Large tier (PLAN 5)

    /// Writes a piece list (temp name, fsync, rename).
    public func writePieces(_ spans: [PieceSpan], addLength: Int, name: String) throws {
        try Self.writeDurably(Data(PieceList.encode(spans, addLength: addLength)), to: buffers.appendingPathComponent(name),
                              syncDirectory: false)
    }

    /// Writes the add-buffer bytes `range` into `buffers/<name>` at the same offsets and fsyncs it (an in-memory
    /// add buffer whose document became large: only new bytes are written each time).
    public func writeAdd(_ add: AddBuffer, range: Range<Int>, name: String) throws {
        let fd = open(snapshotPath(name), O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SessionStoreError.system(errno) }
        defer { close(fd) }
        var failed: Int32 = 0
        var at = range.lowerBound
        add.forEachRun(in: range) { run in
            var done = 0
            while failed == 0, done < run.count {
                let n = pwrite(fd, run.baseAddress! + done, run.count - done, off_t(at + done))
                if n < 0 { if errno != EINTR { failed = errno }; continue }
                done += n
            }
            at += run.count
        }
        if failed != 0 { throw SessionStoreError.system(failed) }
        guard fsync(fd) == 0 else { throw SessionStoreError.system(errno) }
    }

    /// Copies an original that is not in the container (an in-memory small file, or a large file mapped in place)
    /// to `buffers/<name>` once, streamed from the bytes the document sees (temp name, fsync, rename).
    public func writeOriginal(_ source: ByteSource, name: String) throws {
        let dst = snapshotPath(name), tmp = dst + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SessionStoreError.system(errno) }
        var failed: Int32 = 0
        var done = 0
        while failed == 0, done < source.count {
            let n = write(fd, source.base! + done, min(1 << 20, source.count - done))
            if n < 0 { if errno != EINTR { failed = errno } } else { done += n }
        }
        if failed == 0, fsync(fd) != 0 { failed = errno }
        close(fd)
        if failed == 0, rename(tmp, dst) != 0 { failed = errno }
        if failed != 0 {
            unlink(tmp)
            throw SessionStoreError.system(failed)
        }
    }

    /// Rebuilds a journaled buffer: maps the original and the add buffer (file-backed from now on, appending after
    /// `addLength`) and the piece list. `pendingIndex` is a mapped original whose line index is still to be built.
    public func restoreJournal(_ j: JournalRecord) throws -> (tree: PieceTree, pendingIndex: ByteSource?) {
        do {
            let original = try j.original.map { try ByteSource(path: snapshotPath($0)) } ?? ByteSource(bytes: [UInt8]())
            guard original.count == j.originalLength,
                  let data = FileManager.default.contents(atPath: snapshotPath(j.pieces)),
                  let list = PieceList.decode(Array(data)), list.addLength == j.addLength else { throw SessionStoreError.encoding }
            let add = try AddBuffer(path: snapshotPath(j.add), validLength: j.addLength)
            guard let tree = PieceTree(original: original, add: add, spans: list.spans), tree.byteCount == j.length
            else { throw SessionStoreError.encoding }
            return (tree, tree.newlinesKnown ? nil : original)
        } catch let e as SystemError {
            throw SessionStoreError.system(e.code)
        }
    }

    /// Temp file, write, fsync, rename, fsync the directory (so the rename survives power loss).
    static func writeDurably(_ data: Data, to url: URL, syncDirectory: Bool = true) throws {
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
        guard syncDirectory else { return }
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

    // MARK: Early read

    /// Both manifests, read and decoded on a background thread started at launch (`prefetch`).
    private final class Prefetch: @unchecked Sendable {
        let directory: URL
        let done = DispatchSemaphore(value: 0)
        var current: (Data, SessionManifest)?
        var backup: (Data, SessionManifest)?
        init(directory: URL) { self.directory = directory }
    }
    nonisolated(unsafe) private static var prefetched: Prefetch?

    /// Starts reading and decoding the manifests of `directory` on a background thread, so it overlaps the app's
    /// own launch work; the next `load()` of a store in that directory uses the result. Decoding the first time
    /// costs several ms (plist decoder and type metadata). Call at most once, before any store loads.
    public static func prefetch(directory: URL) {
        let p = Prefetch(directory: directory)
        prefetched = p
        let store = SessionStoreFiles(directory: directory)
        Thread.detachNewThread {
            p.current = read(store.manifest)
            p.backup = read(store.backup)
            p.done.signal()
        }
    }

    private static func takePrefetch(for directory: URL) -> Prefetch? {
        guard let p = prefetched, p.directory == directory else { return nil }
        prefetched = nil
        p.done.wait()
        return p
    }

    private static func read(_ url: URL) -> (Data, SessionManifest)? {
        (try? Data(contentsOf: url)).flatMap { d in decode(d).map { (d, $0) } }
    }

    /// Nil if the data is not a manifest of this schema or the checksum does not match.
    public static func decode(_ data: Data) -> SessionManifest? {
        guard let env = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let schema = env["schema"] as? Int,
              let payload = env["payload"] as? Data,
              env["checksum"] as? String == String(FNV1a.hash(payload), radix: 16) else { return nil }
        switch schema {
        case SessionManifest.schemaVersion: return try? PropertyListDecoder().decode(SessionManifest.self, from: payload)
        case 1: return (try? PropertyListDecoder().decode(SessionManifestV1.self, from: payload))?.upgraded
        default: return nil
        }
    }

    /// Schema 1 encoding, for tests of the upgrade path.
    static func encodeV1(_ m: SessionManifestV1) throws -> Data {
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        let payload = try enc.encode(m)
        let envelope: [String: Any] = ["schema": 1, "checksum": String(FNV1a.hash(payload), radix: 16), "payload": payload]
        return try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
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

/// The manifest file names in a session directory.
private struct SessionStoreFiles {
    let manifest: URL
    let backup: URL
    init(directory: URL) {
        manifest = directory.appendingPathComponent("session.plist")
        backup = directory.appendingPathComponent("session.plist.bak")
    }
}
