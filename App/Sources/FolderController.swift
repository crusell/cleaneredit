import AppKit
import CoreServices
import EditorCore

/// An open folder (PLAN 3.11, 4 File access): sandbox access through the open panel or a security-scoped bookmark,
/// the file index built in the background and kept current from FSEvents, and file operations. One per window.
///
/// Threading: the index walk, event handling and file operations run on one serial utility queue, so events that
/// arrive during the first walk are applied after it, in order. Results come back to the main thread.
@MainActor
final class FolderController {
    /// The folder as opened (bookmark-resolved URL).
    let url: URL
    /// Its real path (FSEvents reports real paths).
    let root: String
    let index: FolderIndex
    /// Security-scoped bookmark, for the session (PLAN 4); made in the background when the folder came from a panel.
    private(set) var bookmark: Data?
    private var accessing = false
    private var stream: FSEventStreamRef?
    private var events: EventSink?
    private let queue = DispatchQueue(label: "org.cleaneredit.folder", qos: .utility)
    private var closed = false

    /// The index changed (built, or updated from events).
    var onIndexChange: (() -> Void)?
    /// Directories (relative; "" is the root) whose listing may have changed. Nil: everything.
    var onDirectoriesChange: (([String]?) -> Void)?
    /// Time the first index walk took, and the main-thread time it was reported at.
    private(set) var indexMs: Double?

    /// User exclude list, gitignore syntax (PLAN 3.11). No Settings window yet (Phase 9): `defaults write`.
    static let excludesKey = "FolderExcludePatterns"
    static var excludes: [String] { UserDefaults.standard.stringArray(forKey: excludesKey) ?? [] }

    init(url: URL, bookmark: Data?) {
        self.url = url
        accessing = url.startAccessingSecurityScopedResource()
        root = Self.realPath(url)
        index = FolderIndex(scanner: FolderScanner(root: root, excludes: Self.excludes))
        self.bookmark = bookmark
    }

    var name: String { url.lastPathComponent }

    /// Starts watching, then builds the index in the background.
    func start() {
        startStream()
        let index = self.index
        let needsBookmark = bookmark == nil
        let url = self.url
        let start = Perf.now()
        queue.async { [weak self] in
            let state = Perf.signposter.beginInterval("FolderIndex")
            let data = needsBookmark ? try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                             relativeTo: nil) : nil
            index.build()
            Perf.signposter.endInterval("FolderIndex", state)
            let ms = Perf.ms(Perf.now() - start)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    if let data { self.bookmark = data }
                    self.indexMs = ms
                    self.onIndexChange?()
                }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        if accessing { url.stopAccessingSecurityScopedResource() }
        accessing = false
    }

    /// `path` relative to the root, or nil when outside it.
    func relativePath(_ u: URL) -> String? {
        Self.relative(Self.realPath(u), root: root)
    }

    /// `realpath`, or the standardized path when it fails (a file that is gone).
    nonisolated static func realPath(_ u: URL) -> String {
        guard let p = realpath(u.path, nil) else { return u.standardizedFileURL.path }
        defer { free(p) }
        return String(validatingCString: p) ?? u.standardizedFileURL.path
    }

    nonisolated static func relative(_ p: String, root: String) -> String? {
        if p == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        return p.hasPrefix(prefix) ? String(p.dropFirst(prefix.count)) : nil
    }

    func absoluteURL(_ rel: String) -> URL {
        rel.isEmpty ? URL(fileURLWithPath: root, isDirectory: true) : URL(fileURLWithPath: root + "/" + rel)
    }

    /// Runs `work` on the folder queue (file operations, previews: never file I/O on the main thread, PLAN 3.12).
    nonisolated func perform(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

    // MARK: FSEvents

    /// Receives FSEvents callbacks on the folder queue.
    final class EventSink: Sendable {
        let handle: @Sendable ([String], [FSEventStreamEventFlags]) -> Void
        init(_ handle: @escaping @Sendable ([String], [FSEventStreamEventFlags]) -> Void) { self.handle = handle }
    }

    nonisolated static let structuralFlags = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
        | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged

    /// 0.1 s latency, file-level events (PLAN 8 Phase 5: external changes show within 1 s).
    private func startStream() {
        let root = self.root
        let index = self.index
        let sink = EventSink { [weak self] paths, flags in
            var changes: [FolderIndex.Change] = []
            var dirs = Set<String>()
            var everything = false
            for (p, f) in zip(paths, flags) {
                let flag = Int(f)
                if flag & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0 {
                    everything = true
                }
                // Content and metadata changes (writes, the access time a read updates, xattrs) change neither the
                // index nor a listing; only creations, removals and renames do. A `.gitignore` written in place
                // changes the rules, so its events always pass (the index rebuilds).
                if flag & FolderController.structuralFlags == 0 && !p.hasSuffix("/.gitignore") { continue }
                var path = p
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                guard let rel = FolderController.relative(path, root: root) else { continue }
                let isDir = flag & kFSEventStreamEventFlagItemIsDir != 0
                let structural = flag & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed
                                         | kFSEventStreamEventFlagMustScanSubDirs) != 0
                changes.append(FolderIndex.Change(rel, rescan: (isDir && structural) || flag & kFSEventStreamEventFlagMustScanSubDirs != 0))
                if !rel.isEmpty {
                    dirs.insert((rel as NSString).deletingLastPathComponent)
                }
                if isDir { dirs.insert(rel) }
            }
            if everything { changes.append(FolderIndex.Change("", rescan: true)) }
            guard !changes.isEmpty || everything else { return }
            let changed = index.isBuilt ? index.apply(changes) : false
            let changedDirs = everything ? nil : Array(dirs)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.closed else { return }
                    if changed { self.onIndexChange?() }
                    self.onDirectoriesChange?(changedDirs)
                }
            }
        }
        events = sink
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                                             | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(nil, folderEventCallback, &context, [root] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags) else {
            Perf.log.error("FSEventStreamCreate failed for the folder")
            return
        }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    // MARK: Directory listings (sidebar)

    /// One sidebar entry.
    struct Entry: Sendable {
        let name: String
        let isDirectory: Bool
    }

    /// Lists directory `rel` off the main thread: hidden directories, `.DS_Store` and the user's excludes are
    /// left out (gitignored files are shown; they are only left out of the index). Directories first, then
    /// Finder order.
    func list(_ rel: String, done: @escaping @MainActor ([Entry]?) -> Void) {
        let dir = absoluteURL(rel)
        let excludes = IgnoreStack([IgnoreFile(lines: Self.excludes)])
        queue.async {
            let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                                     options: [])
            let entries: [Entry]? = urls.map { urls in
                var out: [Entry] = []
                for u in urls {
                    let name = u.lastPathComponent
                    let isDir = u.isDirectory
                    if isDir ? name.hasPrefix(".") : name == ".DS_Store" { continue }
                    if excludes.isIgnored(rel.isEmpty ? name : rel + "/" + name, isDirectory: isDir) { continue }
                    out.append(Entry(name: name, isDirectory: isDir))
                }
                return out.sorted { a, b in
                    a.isDirectory != b.isDirectory ? a.isDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(entries) } }
        }
    }
}

extension URL {
    /// Whether the item at this URL is a directory (false when it cannot be read).
    var isDirectory: Bool { (try? resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
}

/// FSEvents callback (on the folder queue; not main-actor isolated): hands paths and flags to the stream's sink.
private let folderEventCallback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
    guard let info else { return }
    let sink = Unmanaged<FolderController.EventSink>.fromOpaque(info).takeUnretainedValue()
    let array = unsafeBitCast(paths, to: NSArray.self)
    let ps = (0..<count).compactMap { array[$0] as? String }
    let fs = (0..<count).map { flags[$0] }
    sink.handle(ps, fs)
}
