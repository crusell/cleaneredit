import AppKit
import EditorCore
import Foundation
import os
import SessionCore

/// An open buffer: piece tree over the (cloned) original plus edit state, encoding and line endings.
/// No NSDocument (PLAN 3.10). Saving is atomic through the item-replacement directory (PLAN 3.2); an
/// `NSFilePresenter` reports external changes, moves and deletions (PLAN 3.2, 4).
@MainActor
final class Document {
    private(set) var url: URL?
    let buffer: EditBuffer
    private(set) var encoding: EncodingInfo = .utf8
    private(set) var lineEndings = LineEndingStats()
    /// NUL bytes in the first block: probably binary, so editing is disabled (PLAN 3.9).
    private(set) var isReadOnly = false
    /// The file was deleted on disk while open; the text is kept and counts as unsaved.
    private(set) var isMissingOnDisk = false
    /// Changed on disk while the buffer had unsaved edits; the window asks what to do.
    private(set) var hasExternalConflict = false
    /// Path of the APFS clone in the container, when the original was large enough to map.
    private(set) var clonePath: String?
    /// Container file with the transcoded text of a large non-UTF-8 file.
    private(set) var transcodedPath: String?
    private(set) var isLarge = false
    /// The on-disk file this buffer is based on, as of its last load, save or "keep mine" (PLAN 5 conflicts):
    /// a restored dirty buffer whose file no longer matches it is a conflict.
    private(set) var baseFingerprint: FileFingerprint?

    /// Text changed outside the editor view (line index ready, reload). Set by the view showing the document.
    var onChange: (() -> Void)?
    /// Name, dirty state, encoding, conflict or file state changed. Set by the window.
    var onStateChange: (() -> Void)?

    private(set) var lineIndexMs: Double?
    /// Time spent in `init(url:)` (clone + map + tree), for measurements.
    private(set) var openMs: Double = 0

    private let presenter = FilePresenter()
    private var accessingURL: URL?
    private var diskStamp: DiskStamp?
    /// One per source: a reload starts a new index, and the old one still fills in the undo snapshots over its source.
    private var indexTasks: [Task<Void, Never>] = []
    private var presenting = false

    var displayName: String { url?.lastPathComponent ?? "Untitled" }
    var tree: PieceTree { buffer.tree }
    var isDirty: Bool { buffer.isDirty || isMissingOnDisk }
    /// Style for new lines: the document's majority line ending (PLAN 3.9).
    var newlineStyle: LineEnding { lineEndings.majority }

    init() {
        buffer = EditBuffer(tree: PieceTree([UInt8]()))
    }

    /// An Untitled buffer with `tree` as unsaved text (Open Both, Recover…).
    init(untitled tree: PieceTree, encoding: EncodingInfo = .utf8) {
        buffer = EditBuffer(tree: tree)
        buffer.markUnsaved()
        self.encoding = encoding
        lineEndings = LineEndingStats.detect(in: tree)
        isLarge = tree.byteCount >= ByteSource.smallFileLimit
    }

    /// Opens `url`. Large files are cloned into the container and the clone is mapped (PLAN 3.2); if cloning
    /// fails (other volume, network share) the original is mapped directly. The line index runs in the background.
    init(url: URL, encoding forced: TextEncoding? = nil) throws {
        let start = Perf.now()
        if url.startAccessingSecurityScopedResource() { accessingURL = url }
        let loaded: Loaded
        do { loaded = try Document.load(url, encoding: forced) } catch {
            accessingURL?.stopAccessingSecurityScopedResource()
            throw error
        }
        buffer = EditBuffer(tree: loaded.text.tree)
        self.url = url
        apply(loaded)
        openMs = Perf.ms(Perf.now() - start)
        startPresenting()
    }

    // MARK: Session restore (PLAN 5)

    /// Restores a tab from the session manifest: its snapshot if it had unsaved text, else the file through its
    /// bookmark. Returns the document and the bookmark to keep (refreshed if it was stale).
    /// - A snapshot whose file changed on disk since is restored with a conflict flag (keep mine / reload / both).
    /// - A snapshot whose file is gone (or bookmark dead) is restored as unsaved text that remembers its path.
    /// - A clean file reopens from disk; if it changed, that is simply the new content.
    static func restore(_ r: TabRecord, snapshotPath: String?) throws -> (Document, Data?) {
        var url = r.path.map { URL(fileURLWithPath: $0) }
        var bookmark = r.bookmark
        if let data = r.bookmark {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil,
                                bookmarkDataIsStale: &stale) {
                url = u
                if stale {
                    let ok = u.startAccessingSecurityScopedResource()
                    bookmark = (try? u.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil,
                                                    relativeTo: nil)) ?? data
                    if ok { u.stopAccessingSecurityScopedResource() }
                }
            }
        }
        let encoding = EncodingInfo(TextEncoding(rawValue: r.encoding) ?? .utf8, bom: r.hasBOM)
        if let snapshotPath {
            return (try Document(snapshot: snapshotPath, url: url, record: r, encoding: encoding), bookmark)
        }
        guard let url else { return (Document(), nil) }
        // The recorded encoding (perhaps a Reopen with Encoding) holds only for the same file contents.
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let unchanged = r.fingerprint != nil && FileFingerprint(path: url.resolvingSymlinksInPath().path) == r.fingerprint
        return (try Document(url: url, encoding: unchanged ? encoding.encoding : nil), bookmark)
    }

    private init(snapshot path: String, url: URL?, record r: TabRecord, encoding: EncodingInfo) throws {
        let text: LoadedText
        do { text = try DocumentIO.loadSnapshot(path: path) } catch {
            throw DocumentError(error, url: url ?? URL(fileURLWithPath: path))
        }
        buffer = EditBuffer(tree: text.tree)
        buffer.markUnsaved()
        self.url = url
        self.encoding = encoding
        lineEndings = text.lineEndings
        isReadOnly = r.isReadOnly
        isLarge = text.tree.byteCount >= ByteSource.smallFileLimit
        baseFingerprint = r.fingerprint
        if let url {
            if url.startAccessingSecurityScopedResource() { accessingURL = url }
            let p = url.resolvingSymlinksInPath().path
            if let now = FileFingerprint(path: p) {
                diskStamp = DiskStamp(path: p)
                hasExternalConflict = now != r.fingerprint
            } else {
                isMissingOnDisk = true
            }
            startPresenting()
        }
        if let src = text.pendingIndex { startLineIndex(src, snapshot: text.tree) }
    }

    /// Stops file presentation and security-scoped access (tab closed).
    func close() {
        for t in indexTasks { t.cancel() }
        if presenting { NSFileCoordinator.removeFilePresenter(presenter) }
        presenting = false
        accessingURL?.stopAccessingSecurityScopedResource()
        accessingURL = nil
    }

    // MARK: Loading

    private struct Loaded {
        let text: LoadedText
        let clone: String?
        let stamp: DiskStamp?
        let fingerprint: FileFingerprint?
    }

    private static func load(_ url: URL, encoding: TextEncoding?) throws -> Loaded {
        // Resolved so a symlink's size is its target's and the clone is of the target, not of the link.
        let path = url.resolvingSymlinksInPath().path
        let stamp = DiskStamp(path: path)
        let fingerprint = FileFingerprint(path: path)
        var mapPath = path
        var clone: String?
        let dir = buffersDirectory()
        if (stamp?.size ?? 0) >= ByteSource.smallFileLimit, let dir {
            let dst = dir.appendingPathComponent(UUID().uuidString + ".orig").path
            do {
                try FileClone.clone(path, to: dst)
                mapPath = dst
                clone = dst
            } catch {
                Perf.log.info("clone failed (\(error.code)), mapping original")
            }
        }
        do {
            let text = try DocumentIO.load(path: mapPath, encoding: encoding, scratchDirectory: dir?.path)
            return Loaded(text: text, clone: clone, stamp: stamp, fingerprint: fingerprint)
        } catch {
            if let clone { try? FileManager.default.removeItem(atPath: clone) }
            throw DocumentError(error, url: url)
        }
    }

    private func apply(_ loaded: Loaded) {
        let text = loaded.text
        encoding = text.encoding
        lineEndings = text.lineEndings
        isReadOnly = text.hasNUL
        clonePath = loaded.clone
        transcodedPath = text.transcodedPath
        diskStamp = loaded.stamp
        baseFingerprint = loaded.fingerprint
        isLarge = (loaded.stamp?.size ?? 0) >= ByteSource.smallFileLimit
        isMissingOnDisk = false
        hasExternalConflict = false
        if let src = text.pendingIndex { startLineIndex(src, snapshot: text.tree) }
    }

    /// Index in the background, then give every snapshot over the source its newline counts.
    private func startLineIndex(_ source: ByteSource, snapshot: PieceTree) {
        let start = Perf.now()
        indexTasks.append(Task.detached(priority: .utility) { [weak self] in
            let counts = await LineIndex.build(source)
            let indexed = snapshot.withNewlineCounts(counts)
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.buffer.applyNewlineCounts(counts, source: source, known: (snapshot, indexed))
                self.lineIndexMs = Perf.ms(Perf.now() - start)
                malloc_zone_pressure_relief(nil, 0)   // return the index workers' buffers
                self.onChange?()
                self.onStateChange?()
            }
        })
    }

    /// Re-reads the file (external change, or reopen with another encoding). One undo step.
    func reload(encoding forced: TextEncoding? = nil) throws {
        guard let url else { return }
        let loaded = try Document.load(url, encoding: forced)
        let after = FileFormat(encoding: loaded.text.encoding, lineEndings: loaded.text.lineEndings,
                               isReadOnly: loaded.text.hasNUL)
        buffer.replaceAll(with: loaded.text.tree, name: forced == nil ? "Reload" : "Reopen with Encoding",
                          stateBefore: fileFormat, stateAfter: after)
        buffer.markSaved()
        apply(loaded)
        onChange?()
        onStateChange?()
    }

    /// What a reload changes besides the text, kept in its undo step: undoing a Reopen with Encoding must not
    /// leave the old text paired with the new encoding.
    private struct FileFormat: Sendable {
        let encoding: EncodingInfo
        let lineEndings: LineEndingStats
        let isReadOnly: Bool
    }

    private var fileFormat: FileFormat {
        FileFormat(encoding: encoding, lineEndings: lineEndings, isReadOnly: isReadOnly)
    }

    private func restore(_ state: (any Sendable)?) {
        guard let f = state as? FileFormat else { return }
        encoding = f.encoding
        lineEndings = f.lineEndings
        isReadOnly = f.isReadOnly
        onStateChange?()
    }

    /// Undo and redo through the document, so a reload step also restores the encoding and line endings.
    @discardableResult
    func undo() -> Bool {
        let step = buffer.undoStack.last
        guard buffer.undo() else { return false }
        restore(step?.stateBefore)
        return true
    }

    @discardableResult
    func redo() -> Bool {
        let step = buffer.redoStack.last
        guard buffer.redo() else { return false }
        restore(step?.stateAfter)
        return true
    }

    // MARK: Saving

    /// Saves to `target` (default: the document's URL) in the document's encoding. Existing files are replaced
    /// atomically: the new bytes go to the item-replacement directory, are fsynced, then swapped in with
    /// `replaceItemAt`, inside a file coordinator so this document's presenter is not notified of its own write.
    func save(to target: URL? = nil, encoding newEncoding: EncodingInfo? = nil) throws {
        guard let dest = target ?? url else { return }
        let enc = newEncoding ?? encoding
        let snapshot = buffer.tree
        let fm = FileManager.default
        var accessedDest = false
        if dest != accessingURL, dest.startAccessingSecurityScopedResource() { accessedDest = true }
        var coordinationError: NSError?
        var writeError: Error?
        // Write through a symlink to its target; replacing the link itself would turn it into a regular file.
        let writeURL = dest.resolvingSymlinksInPath()
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: writeURL, options: .forReplacing,
                                                               error: &coordinationError) { dest in
            do {
                if fm.fileExists(atPath: dest.path) {
                    let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
                    defer { try? fm.removeItem(at: dir) }
                    let tmp = dir.appendingPathComponent(dest.lastPathComponent)
                    try DocumentIO.write(snapshot, as: enc, toPath: tmp.path)
                    _ = try fm.replaceItemAt(dest, withItemAt: tmp)
                } else {
                    // A new file (Save As, or the original was deleted): no file to swap with.
                    try DocumentIO.write(snapshot, as: enc, toPath: dest.path)
                }
            } catch {
                writeError = error
            }
        }
        if let e = writeError ?? coordinationError {
            if accessedDest { dest.stopAccessingSecurityScopedResource() }
            throw DocumentError(e, url: dest)
        }
        if dest != url {
            accessingURL?.stopAccessingSecurityScopedResource()
            accessingURL = accessedDest ? dest : nil
            url = dest
            presenter.url = dest
            startPresenting()
        }
        encoding = enc
        diskStamp = DiskStamp(path: writeURL.path)
        baseFingerprint = FileFingerprint(path: writeURL.path)
        isMissingOnDisk = false
        hasExternalConflict = false
        buffer.markSaved()
        NSDocumentController.shared.noteNewRecentDocumentURL(dest)
        onStateChange?()
    }

    // MARK: External changes (NSFilePresenter)

    private func startPresenting() {
        guard let url, !presenting else { return }
        presenting = true
        presenter.url = url
        presenter.onChange = { [weak self] in self?.diskChanged() }
        presenter.onMove = { [weak self] newURL in
            guard let self else { return }
            self.url = newURL
            self.onStateChange?()
        }
        presenter.onDelete = { [weak self] in
            guard let self else { return }
            self.isMissingOnDisk = true
            self.diskStamp = nil
            self.onStateChange?()
        }
        NSFileCoordinator.addFilePresenter(presenter)
    }

    private func diskChanged() {
        guard let url else { return }
        let stamp = DiskStamp(path: url.resolvingSymlinksInPath().path)
        guard let stamp, stamp != diskStamp else { return }      // our own save, or metadata only
        if isDirty {
            hasExternalConflict = true
            diskStamp = stamp
            onStateChange?()
        } else {
            do { try reload() } catch { Perf.log.error("reload failed: \(error.localizedDescription)") }
        }
    }

    /// The user chose to keep the edited buffer after an external change.
    func keepBufferAfterConflict() {
        hasExternalConflict = false
        if let url { baseFingerprint = FileFingerprint(path: url.resolvingSymlinksInPath().path) }
        onStateChange?()
    }

    // MARK: Container

    static func buffersDirectory() -> URL? {
        guard let root = SessionPaths.root else { return nil }
        let dir = root.appendingPathComponent("buffers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Clones and transcoded files are never referenced by the session (the large tier is Phase 3; Phase 2
    /// snapshots every dirty buffer as text), so those left from a previous run are unreferenced.
    static func cleanUpBuffers() {
        guard let dir = buffersDirectory(),
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for item in items where ["orig", "utf8"].contains(item.pathExtension) { try? FileManager.default.removeItem(at: item) }
    }
}

/// Size and modification time, to tell real external changes from our own saves and metadata-only events.
struct DiskStamp: Equatable {
    let size: Int
    let mtimeSec: Int
    let mtimeNsec: Int

    init?(path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        size = Int(st.st_size)
        mtimeSec = st.st_mtimespec.tv_sec
        mtimeNsec = st.st_mtimespec.tv_nsec
    }
}

/// A user-facing error for open and save failures.
struct DocumentError: LocalizedError {
    let message: String
    let detail: String?
    let unrepresentableOffset: Int?

    init(_ error: Error, url: URL) {
        let name = url.lastPathComponent
        switch error {
        case DocumentIOError.unrepresentable(let offset):
            self = DocumentError(message: "“\(name)” can’t be saved in this encoding.",
                                 detail: "The text contains characters the encoding cannot represent.", offset: offset)
        case DocumentIOError.undecodable(let enc):
            self = DocumentError(message: "“\(name)” can’t be opened as \(enc.displayName).",
                                 detail: "The file has an odd number of bytes.", offset: nil)
        case DocumentIOError.system(let e):
            self = DocumentError(message: "“\(name)” couldn’t be read or written.",
                                 detail: String(cString: strerror(e.code)), offset: nil)
        case let e as DocumentError:
            self = e
        default:
            self = DocumentError(message: "“\(name)” couldn’t be read or written.", detail: error.localizedDescription, offset: nil)
        }
    }

    private init(message: String, detail: String?, offset: Int?) {
        self.message = message
        self.detail = detail
        unrepresentableOffset = offset
    }

    var errorDescription: String? { message }
    var recoverySuggestion: String? { detail }
}

/// `NSFilePresenter` for one document. `presentedItemURL` may be read on any thread, so it is lock-protected;
/// callbacks arrive on the main queue and are forwarded to the main-actor document.
final class FilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<URL?>(initialState: nil)
    var url: URL? {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
    @MainActor var onChange: (() -> Void)?
    @MainActor var onMove: ((URL) -> Void)?
    @MainActor var onDelete: (() -> Void)?

    var presentedItemURL: URL? { url }
    let presentedItemOperationQueue = OperationQueue.main

    func presentedItemDidChange() {
        MainActor.assumeIsolated { onChange?() }
    }

    func presentedItemDidMove(to newURL: URL) {
        url = newURL
        MainActor.assumeIsolated { onMove?(newURL) }
    }

    func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        MainActor.assumeIsolated { onDelete?() }
        completionHandler(nil)
    }
}
