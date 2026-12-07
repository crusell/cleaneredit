import AppKit
import EditorCore
import Foundation
import os
import SessionCore

/// An open buffer: piece tree over the (cloned) original plus edit state, encoding and line endings.
/// No NSDocument (PLAN 3.10). Saving is atomic through the item-replacement directory (PLAN 3.2); an
/// `NSFilePresenter` reports external changes, moves and deletions (PLAN 3.2, 4).
///
/// Large files (PLAN 3.2, Phase 3): the original is APFS-cloned into the container and the clone is mapped, so
/// nothing another process does to the original can reach the buffer; edits go to a file-backed add buffer in the
/// container. If cloning fails (another volume) the original is mapped directly: the map guard (`CMapGuard`) keeps
/// a truncation from crashing the app, and the document refuses to save text it lost. Large non-UTF-8 files are
/// transcoded in the background with progress. Large saves can stream in the background; afterwards the tree is
/// rebuilt over a clone of the saved file.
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
    /// A large file mapped in place because it could not be cloned (other volume, PLAN 3.2 fallback).
    private(set) var isUncloned = false
    /// The on-disk file this buffer is based on, as of its last load, save or "keep mine" (PLAN 5 conflicts):
    /// a restored dirty buffer whose file no longer matches it is a conflict.
    private(set) var baseFingerprint: FileFingerprint?
    /// Fraction done while a large file is transcoded in the background (PLAN 3.9); nil once loaded.
    private(set) var loadProgress: Double?
    /// Fraction done while a background save streams the text (PLAN 3.2); nil otherwise.
    private(set) var saveProgress: Double?
    /// Restored from a large-tier hot-exit journal (PLAN 5), for the harness.
    private(set) var restoredFromJournal = false

    /// Text changed outside the editor view (line index ready, reload). Set by the view showing the document.
    var onChange: (() -> Void)?
    /// Name, dirty state, encoding, conflict, progress or file state changed. Set by the window.
    var onStateChange: (() -> Void)?
    /// A background load failed (the tab cannot show the file). Set by the window.
    var onLoadFailed: ((Error) -> Void)?

    private(set) var lineIndexMs: Double?
    /// Time spent in `init(url:)` (clone + map + tree), for measurements.
    private(set) var openMs: Double = 0

    /// Tests and the truncation probe (`--no-clone`): map large files in place as if cloning had failed.
    static var cloningDisabled = CommandLine.arguments.contains("--no-clone")
    /// Tests: the container directory for clones and add buffers (default: the session's `buffers/`). Set before
    /// documents open.
    nonisolated(unsafe) static var buffersOverride: URL?

    private let presenter = FilePresenter()
    private var accessingURL: URL?
    private var diskStamp: DiskStamp?
    /// One per source: a reload starts a new index, and the old one still fills in the undo snapshots over its source.
    private var indexTasks: [Task<Void, Never>] = []
    private var loadTask: Task<Void, Never>?
    /// Closed (tab gone): a background save that finishes afterwards changes nothing here.
    private var isClosed = false
    private var presenting = false
    /// Container files this document created or adopted (clones, transcoded text, add buffers). Retired when no
    /// longer the current ones (after a reload or a save) and when the document closes; see `ContainerFiles`.
    private var ownedFiles: Set<String> = []

    var displayName: String { url?.lastPathComponent ?? "Untitled" }
    var tree: PieceTree { buffer.tree }
    var isDirty: Bool { buffer.isDirty || isMissingOnDisk }
    /// Style for new lines: the document's majority line ending (PLAN 3.9).
    var newlineStyle: LineEnding { lineEndings.majority }
    /// Part of the mapped original vanished (truncated by another process on a volume where the mapping could not
    /// keep the old bytes); the lost bytes read as zeros. Such a document is not edited or saved any more.
    var isSourceDamaged: Bool { tree.original.faultCount > 0 }
    var isEditable: Bool { !isReadOnly && loadProgress == nil && replaceProgress == nil && !isSourceDamaged }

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
    /// fails (other volume, network share) the original is mapped directly. The line index runs in the background,
    /// and so does transcoding a large non-UTF-8 file (the document is empty and read-only until it is done).
    init(url: URL, encoding forced: TextEncoding? = nil) throws {
        let start = Perf.now()
        if url.startAccessingSecurityScopedResource() { accessingURL = url }
        let prepared = Document.prepare(url)
        self.url = url
        if DocumentIO.needsLongTranscode(path: prepared.mapPath, encoding: forced) {
            buffer = EditBuffer(tree: PieceTree([UInt8]()))
            adopt(prepared)
            startBackgroundLoad(prepared, encoding: forced, reload: false)
        } else {
            let loaded: Loaded
            do { loaded = try Document.read(prepared, url: url, encoding: forced, add: Document.makeAdd(prepared.isLarge)) } catch {
                accessingURL?.stopAccessingSecurityScopedResource()
                throw error
            }
            buffer = EditBuffer(tree: loaded.text.tree)
            apply(loaded)
        }
        openMs = Perf.ms(Perf.now() - start)
        startPresenting()
    }

    // MARK: Session restore (PLAN 5)

    /// Restores a tab from the session manifest: its snapshot or large-tier journal if it had unsaved text, else
    /// the file through its bookmark. Returns the document and the bookmark to keep (refreshed if it was stale).
    /// - Unsaved text whose file changed on disk since is restored with a conflict flag (keep mine / reload / both).
    /// - Unsaved text whose file is gone (or bookmark dead) is restored as unsaved text that remembers its path.
    /// - A clean file reopens from disk; if it changed, that is simply the new content.
    static func restore(_ r: TabRecord, store: SessionStore) throws -> (Document, Data?) {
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
        if let j = r.journal {
            let restored: (tree: PieceTree, pendingIndex: ByteSource?)
            do { restored = try store.restoreJournal(j) } catch {
                throw DocumentError(message: "The unsaved text of “\(url?.lastPathComponent ?? "Untitled")” couldn’t be restored.",
                                    detail: String(describing: error))
            }
            let files = ([j.original, j.add].compactMap { $0 }).map(store.snapshotPath)
            let doc = Document(restored: restored.tree, pendingIndex: restored.pendingIndex, url: url, record: r,
                               encoding: encoding, files: files)
            doc.restoredFromJournal = true
            return (doc, bookmark)
        }
        if let name = r.snapshot {
            let text: LoadedText
            do { text = try DocumentIO.loadSnapshot(path: store.snapshotPath(name)) } catch {
                throw DocumentError(error, url: url ?? URL(fileURLWithPath: store.snapshotPath(name)))
            }
            return (Document(restored: text.tree, pendingIndex: text.pendingIndex, url: url, record: r, encoding: encoding,
                             files: []), bookmark)
        }
        guard let url else { return (Document(), nil) }
        // The recorded encoding (perhaps a Reopen with Encoding) holds only for the same file contents.
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let unchanged = r.fingerprint != nil && FileFingerprint(path: url.resolvingSymlinksInPath().path) == r.fingerprint
        return (try Document(url: url, encoding: unchanged ? encoding.encoding : nil), bookmark)
    }

    /// Unsaved text from the session; `files` are its container files (journal original and add buffer).
    private init(restored tree: PieceTree, pendingIndex: ByteSource?, url: URL?, record r: TabRecord,
                 encoding: EncodingInfo, files: [String]) {
        buffer = EditBuffer(tree: tree)
        buffer.markUnsaved()
        self.url = url
        self.encoding = encoding
        lineEndings = LineEndingStats.detect(in: tree)
        isReadOnly = r.isReadOnly
        isLarge = tree.byteCount >= ByteSource.smallFileLimit
        baseFingerprint = r.fingerprint
        ownedFiles = Set(files)
        if let p = tree.original.path, files.contains(p) { clonePath = p }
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
        if let pendingIndex { startLineIndex(pendingIndex, snapshot: tree) }
    }

    /// Tests: what a killed process leaves behind (no presenter, nothing retired).
    func stopPresentingForTests() {
        for t in indexTasks { t.cancel() }
        if presenting { NSFileCoordinator.removeFilePresenter(presenter) }
        presenting = false
    }

    /// Stops background work, file presentation and security-scoped access, and retires the container files
    /// (tab closed).
    func close() {
        isClosed = true
        for t in indexTasks { t.cancel() }
        loadTask?.cancel()
        replaceTask?.cancel()
        replaceTimer?.invalidate()
        progressTimer?.invalidate()
        if presenting { NSFileCoordinator.removeFilePresenter(presenter) }
        presenting = false
        accessingURL?.stopAccessingSecurityScopedResource()
        accessingURL = nil
        for f in ownedFiles { ContainerFiles.retire(f) }
        ownedFiles.removeAll()
        highlighterStore = nil
    }

    // MARK: Syntax highlighting (PLAN 3.7)

    /// Language chosen in View › Syntax: nil follows detection, `.some(nil)` is Plain Text.
    var syntaxOverride: SyntaxLanguage?? {
        didSet { onStateChange?() }
    }

    /// View › Word Wrap for this document: nil follows the default, on for Markdown (PLAN 3.4).
    var softWrapOverride: Bool? {
        didSet { onStateChange?() }
    }

    var softWrap: Bool { softWrapOverride ?? (syntax == .markdown) }

    /// The highlighting language: chosen, else detected from the file name, then the first line (`#!`).
    var syntax: SyntaxLanguage? {
        if let o = syntaxOverride { return o }
        var head: [UInt8] = []
        tree.forEachChunk(in: 0..<min(tree.byteCount, 256)) { head.append(contentsOf: $0); return true }
        return SyntaxLanguage.detect(fileName: url?.lastPathComponent, firstLine: head.prefix { $0 != 10 })
    }

    private var highlighterStore: Highlighter?
    /// A background parse landed (repaint). Set by the view showing the document.
    var onHighlightUpdate: (() -> Void)?

    /// The highlighter for the current language, or nil when highlighting is off: no language, over the 20 MB
    /// threshold, read-only binary data or still loading.
    var highlighter: Highlighter? {
        guard let lang = syntax, tree.byteCount <= Highlighter.sizeLimit, loadProgress == nil, !isReadOnly else {
            highlighterStore = nil
            return nil
        }
        if highlighterStore?.language != lang {
            Self.setUpGrammarCache()
            let h = Highlighter(language: lang)
            h.onUpdate = { [weak self] in MainActor.assumeIsolated { self?.onHighlightUpdate?() } }
            highlighterStore = h
        }
        return highlighterStore
    }

    private var highlightDropToken = 0

    /// PLAN 3.12: a tab inactive for 30 s drops its syntax tree (reparsed when shown again).
    func noteInactive() {
        highlightDropToken += 1
        let token = highlightDropToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.highlightDropToken == token else { return }
            self.dropHighlighting()
        }
    }

    func noteActive() { highlightDropToken += 1 }

    /// Drops the syntax tree (inactive tab, memory pressure).
    func dropHighlighting() { highlighterStore?.purge() }

    private static var grammarCacheReady = false

    /// Decompressed grammar tables are cached in the container's Caches (Vendor/tree-sitter-grammars/README.md).
    private static func setUpGrammarCache() {
        guard !grammarCacheReady else { return }
        grammarCacheReady = true
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let dir = caches.appendingPathComponent("Grammars", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setGrammarCacheDirectory(dir.path)
    }

    // MARK: Loading

    /// A file about to be read: where it is, what it is mapped from (the clone, or the file itself).
    private struct Prepared: Sendable {
        let path: String
        let mapPath: String
        let clone: String?
        let stamp: DiskStamp?
        let fingerprint: FileFingerprint?
        var isLarge: Bool { (stamp?.size ?? 0) >= ByteSource.smallFileLimit }
    }

    private struct Loaded: Sendable {
        let text: LoadedText
        let prepared: Prepared
    }

    /// Clones a large file into the container (instant on APFS; PLAN 3.2). On failure the file is mapped in place.
    private static func prepare(_ url: URL) -> Prepared {
        // Resolved so a symlink's size is its target's and the clone is of the target, not of the link.
        let path = url.resolvingSymlinksInPath().path
        let stamp = DiskStamp(path: path)
        let fingerprint = FileFingerprint(path: path)
        var mapPath = path
        var clone: String?
        if (stamp?.size ?? 0) >= ByteSource.smallFileLimit, let dir = buffersDirectory() {
            let dst = dir.appendingPathComponent(UUID().uuidString + ".orig").path
            do throws(SystemError) {
                if cloningDisabled { throw SystemError(code: ENOTSUP) }
                try FileClone.clone(path, to: dst)
                mapPath = dst
                clone = dst
            } catch {
                Perf.log.info("clone failed (\(error.code)), mapping original")
            }
        }
        return Prepared(path: path, mapPath: mapPath, clone: clone, stamp: stamp, fingerprint: fingerprint)
    }

    /// Reads a prepared file (off the main thread for long transcodes). Removes the clone if reading fails.
    nonisolated private static func read(_ p: Prepared, url: URL, encoding: TextEncoding?, add: AddBuffer,
                                         progress: ((Double) -> Bool)? = nil) throws -> Loaded {
        do {
            let text = try DocumentIO.load(path: p.mapPath, encoding: encoding, scratchDirectory: buffersDirectory()?.path,
                                           add: add, progress: progress)
            return Loaded(text: text, prepared: p)
        } catch {
            if let clone = p.clone { unlink(clone) }
            if let path = add.path { unlink(path) }
            throw DocumentError(error, url: url)
        }
    }

    /// A file-backed add buffer in the container for large documents (PLAN 3.2, 5), else an in-memory one.
    private static func makeAdd(_ large: Bool) -> AddBuffer {
        guard large, let dir = buffersDirectory(),
              let add = try? AddBuffer(path: dir.appendingPathComponent(UUID().uuidString + ".add").path) else { return AddBuffer() }
        return add
    }

    /// File facts known before reading (a background load shows the file's name and state meanwhile).
    private func adopt(_ p: Prepared) {
        diskStamp = p.stamp
        baseFingerprint = p.fingerprint
        isLarge = p.isLarge
        isMissingOnDisk = false
        hasExternalConflict = false
    }

    private func apply(_ loaded: Loaded) {
        let text = loaded.text
        let p = loaded.prepared
        encoding = text.encoding
        lineEndings = text.lineEndings
        isReadOnly = text.hasNUL
        adopt(p)
        isUncloned = p.isLarge && p.clone == nil
        // The previous load's container files are not current any more (undo snapshots may still map them).
        let current = Set([p.clone, text.transcodedPath, text.tree.add.path].compactMap { $0 })
        for f in ownedFiles.subtracting(current) { ContainerFiles.retire(f) }
        ownedFiles = current
        clonePath = p.clone
        transcodedPath = text.transcodedPath
        if let src = text.pendingIndex { startLineIndex(src, snapshot: text.tree) }
    }

    /// Index in the background, then give every snapshot over the source its newline counts.
    private func startLineIndex(_ source: ByteSource, snapshot: PieceTree) {
        let start = Perf.now()
        indexTasks.append(Task.detached(priority: .utility) { [weak self] in
            let counts = await LineIndex.build(source)
            guard !Task.isCancelled else { return }
            let indexed = snapshot.withNewlineCounts(counts)
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                // A background save's snapshot that is still the current text gets the counts too, so the save
                // can mark the (now recounted) current tree saved.
                let savingIsCurrent = self.savingTree.map { self.buffer.tree.isIdentical(to: $0) } ?? false
                self.buffer.applyNewlineCounts(counts, source: source, known: (snapshot, indexed))
                if savingIsCurrent { self.savingTree = self.buffer.tree }
                self.lineIndexMs = Perf.ms(Perf.now() - start)
                malloc_zone_pressure_relief(nil, 0)   // return the index workers' buffers
                self.onChange?()
                self.onStateChange?()
            }
        })
    }

    // MARK: Background loading (PLAN 3.9: large transcodes, streamed, with progress)

    private let loadFraction = SharedFraction()
    private var progressTimer: Timer?

    /// Transcodes on a background task; the document stays empty and read-only meanwhile. `reload` makes the
    /// result one undo step (Reopen with Encoding, external change) instead of the initial text.
    private func startBackgroundLoad(_ prepared: Prepared, encoding forced: TextEncoding?, reload: Bool) {
        loadTask?.cancel()
        loadProgress = 0
        loadFraction.set(0)
        let add = Document.makeAdd(true)
        // Owned from now on, so closing the tab mid-load retires them.
        ownedFiles.formUnion([prepared.clone, add.path].compactMap { $0 })
        let fraction = loadFraction
        let url = self.url ?? URL(fileURLWithPath: prepared.path)
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result {
                try Document.read(prepared, url: url, encoding: forced, add: add,
                                  progress: { fraction.set($0); return !Task.isCancelled })
            }
            await MainActor.run {
                guard let self, !Task.isCancelled else {
                    // Superseded or closed after the transcode finished: nothing owns its file.
                    if case .success(let loaded) = result, let t = loaded.text.transcodedPath { unlink(t) }
                    return
                }
                self.finishBackgroundLoad(result, encoding: forced, reload: reload)
            }
        }
        // Progress is polled at 10 Hz only while loading (no timers when idle, PLAN 3.12).
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.loadProgress != nil else { return }
                self.loadProgress = self.loadFraction.value
                self.onStateChange?()
            }
        }
        onStateChange?()
    }

    private func finishBackgroundLoad(_ result: Result<Loaded, Error>, encoding forced: TextEncoding?, reload: Bool) {
        progressTimer?.invalidate()
        progressTimer = nil
        loadTask = nil
        loadProgress = nil
        switch result {
        case .success(let loaded):
            if reload {
                let after = FileFormat(encoding: loaded.text.encoding, lineEndings: loaded.text.lineEndings,
                                       isReadOnly: loaded.text.hasNUL)
                buffer.replaceAll(with: loaded.text.tree, name: forced == nil ? "Reload" : "Reopen with Encoding",
                                  stateBefore: fileFormat, stateAfter: after)
                buffer.markSaved()
            } else {
                buffer.reset(to: loaded.text.tree)
            }
            apply(loaded)
            onChange?()
            onStateChange?()
        case .failure(let error):
            onStateChange?()
            onLoadFailed?(error)
        }
    }

    // MARK: Replace All (PLAN 3.8)

    /// Fraction done while Replace All runs in the background; the document is read-only meanwhile.
    private(set) var replaceProgress: Double?
    private var replaceTask: Task<Void, Never>?
    /// Polls `replaceFraction` at 10 Hz only while Replace All runs (no timers when idle, PLAN 3.12).
    private var replaceTimer: Timer?
    private let replaceFraction = SharedFraction()
    private var replaceDone: ((Result<Int, Error>?) -> Void)?

    /// Replaces every match of `search` with `template` off the main thread, as one undo step: piece edits up to
    /// 100k matches, else the text is streamed into a new original in the container (PLAN 3.8). `done` gets the
    /// number of replacements, or an error (pattern too expensive), or nil when cancelled.
    func replaceAll(_ search: TextSearch, with template: ReplacementTemplate,
                    done: @escaping (Result<Int, Error>?) -> Void) {
        guard isEditable else { return done(nil) }
        let tree = buffer.tree
        let dir = Document.buffersDirectory()?.path
        replaceProgress = 0
        replaceFraction.set(0)
        let fraction = replaceFraction
        replaceDone = done
        replaceTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<ReplaceAllResult?, Error>
            do {
                result = .success(try await search.replaceAll(in: tree, with: template, outputDirectory: dir,
                                                               progress: { fraction.set($0) }))
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                guard let self, !self.isClosed else {
                    if case .success(.rewritten(_, _, let path?)?) = result { unlink(path) }
                    return
                }
                let r = self.finishReplace(result, tree)
                let done = self.replaceDone
                self.replaceDone = nil
                done?(r)
            }
        }
        // Its own timer: a reload can start (and finish) while this runs, and must keep its progress timer.
        replaceTimer?.invalidate()
        replaceTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.replaceProgress != nil else { return }
                self.replaceProgress = self.replaceFraction.value
                self.onStateChange?()
            }
        }
        onStateChange?()
    }

    func cancelReplaceAll() { replaceTask?.cancel() }

    private func finishReplace(_ result: Result<ReplaceAllResult?, Error>, _ tree: PieceTree) -> Result<Int, Error>? {
        replaceTimer?.invalidate()
        replaceTimer = nil
        replaceTask = nil
        replaceProgress = nil
        defer { onStateChange?() }
        // Editing was blocked, so the text is the one searched (a reload could still have replaced it).
        let r: ReplaceAllResult?
        switch result {
        case .failure(let e): return .failure(e)
        case .success(let v): r = v
        }
        guard let r, buffer.tree.isIdentical(to: tree) else {
            if case .rewritten(_, _, let path?)? = r { unlink(path) }
            return nil
        }
        let head = buffer.selection.head
        switch r {
        case .edits(let plan):
            guard !plan.ranges.isEmpty else { return .success(0) }
            buffer.apply(plan.ranges, arena: plan.arena, slices: plan.slices, name: "Replace All") { m in
                SelectionSet(Selection(caret: m.map(head)))
            }
            onChange?()
            return .success(plan.ranges.count)
        case .rewritten(let newTree, let count, let path):
            if let path { ownedFiles.insert(path) }
            buffer.replaceAll(with: newTree, name: "Replace All", selectionAfter: Selection(caret: min(head, newTree.byteCount)))
            onChange?()
            return .success(count)
        }
    }

    /// Re-reads the file (external change, or reopen with another encoding). One undo step. A large transcode
    /// runs in the background.
    func reload(encoding forced: TextEncoding? = nil) throws {
        guard let url else { return }
        // The save would then mark the reloaded text saved and set its own encoding.
        if isSaving { throw DocumentError(message: "“\(displayName)” is being saved.", detail: "Try again when it is done.") }
        let prepared = Document.prepare(url)
        if DocumentIO.needsLongTranscode(path: prepared.mapPath, encoding: forced) {
            startBackgroundLoad(prepared, encoding: forced, reload: true)
            return
        }
        let loaded = try Document.read(prepared, url: url, encoding: forced, add: Document.makeAdd(prepared.isLarge))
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

    /// One save: the snapshot written and where. Sendable, so the write can run off the main thread.
    private struct SaveJob: @unchecked Sendable {
        let snapshot: PieceTree
        let dest: URL
        /// Symlinks resolved: the file actually written.
        let writeURL: URL
        let encoding: EncodingInfo
        let accessedDest: Bool
        let presenter: FilePresenter
    }

    var isSaving: Bool { saveProgress != nil }
    private var saveTimer: Timer?
    /// The text a background save is writing, kept in step with the line index (`startLineIndex`).
    private var savingTree: PieceTree?

    /// Saves to `target` (default: the document's URL) in the document's encoding, on the calling (main) thread.
    /// Existing files are replaced atomically: the new bytes go to the item-replacement directory, are fsynced,
    /// then swapped in with `replaceItemAt`, inside a file coordinator so this document's presenter is not
    /// notified of its own write.
    func save(to target: URL? = nil, encoding newEncoding: EncodingInfo? = nil) throws {
        guard let job = try beginSave(to: target, encoding: newEncoding) else { return }
        var failure: Error?
        do { try Document.write(job, progress: nil) } catch { failure = error }
        try endSave(job, snapshot: job.snapshot, error: failure)
    }

    /// Like `save`, with the write streamed on a background thread and progress in `saveProgress` (large
    /// documents: PLAN 3.12, no work proportional to file size on the main thread). Editing continues meanwhile;
    /// the document is clean afterwards only if the text did not change. `completion` runs on the main thread.
    func saveInBackground(to target: URL? = nil, encoding newEncoding: EncodingInfo? = nil,
                          completion: @escaping @MainActor (Error?) -> Void) {
        let job: SaveJob
        do {
            guard let j = try beginSave(to: target, encoding: newEncoding) else { return completion(nil) }
            job = j
        } catch {
            return completion(error)
        }
        saveProgress = 0
        savingTree = job.snapshot
        saveCompletion = completion
        onStateChange?()
        let fraction = SharedFraction()
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.saveProgress != nil else { return }
                self.saveProgress = fraction.value
                self.onStateChange?()
            }
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            var failure: Error?
            do { try Document.write(job, progress: { fraction.set($0) }) } catch { failure = error }
            let error = failure
            await MainActor.run {
                if let self { self.finishBackgroundSave(job, error: error) } else if job.accessedDest {
                    job.dest.stopAccessingSecurityScopedResource()
                }
            }
        }
    }

    private var saveCompletion: (@MainActor (Error?) -> Void)?

    private func finishBackgroundSave(_ job: SaveJob, error: Error?) {
        saveTimer?.invalidate()
        saveTimer = nil
        saveProgress = nil
        let snapshot = savingTree ?? job.snapshot
        savingTree = nil
        let completion = saveCompletion
        saveCompletion = nil
        if isClosed {
            if job.accessedDest { job.dest.stopAccessingSecurityScopedResource() }
            completion?(error)
            return
        }
        do { try endSave(job, snapshot: snapshot, error: error) } catch {
            onStateChange?()
            completion?(error)
            return
        }
        completion?(nil)
    }

    private func beginSave(to target: URL?, encoding newEncoding: EncodingInfo?) throws -> SaveJob? {
        guard let dest = target ?? url else { return nil }
        if isSaving { throw DocumentError(message: "“\(displayName)” is being saved.", detail: "Try again when it is done.") }
        if isSourceDamaged {
            throw DocumentError(message: "“\(displayName)” can’t be saved.",
                                detail: "Another app truncated the file while it was open, and it could not be protected "
                                    + "by a copy (it is on another volume). Parts of the text were lost. Reload the file, "
                                    + "or copy what you need into a new document.")
        }
        var accessedDest = false
        if dest != accessingURL, dest.startAccessingSecurityScopedResource() { accessedDest = true }
        return SaveJob(snapshot: buffer.tree, dest: dest, writeURL: dest.resolvingSymlinksInPath(),
                       encoding: newEncoding ?? encoding, accessedDest: accessedDest, presenter: presenter)
    }

    /// The coordinated atomic write (any thread).
    nonisolated private static func write(_ job: SaveJob, progress: ((Double) -> Void)?) throws {
        let fm = FileManager.default
        var coordinationError: NSError?
        var writeError: Error?
        // Write through a symlink to its target; replacing the link itself would turn it into a regular file.
        NSFileCoordinator(filePresenter: job.presenter).coordinate(writingItemAt: job.writeURL, options: .forReplacing,
                                                                   error: &coordinationError) { dest in
            do {
                if fm.fileExists(atPath: dest.path) {
                    let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
                    defer { try? fm.removeItem(at: dir) }
                    let tmp = dir.appendingPathComponent(dest.lastPathComponent)
                    try DocumentIO.write(job.snapshot, as: job.encoding, toPath: tmp.path, progress: progress)
                    _ = try fm.replaceItemAt(dest, withItemAt: tmp)
                } else {
                    // A new file (Save As, or the original was deleted): no file to swap with.
                    try DocumentIO.write(job.snapshot, as: job.encoding, toPath: dest.path, progress: progress)
                }
            } catch {
                writeError = error
            }
        }
        if let e = writeError ?? coordinationError { throw DocumentError(e, url: job.dest) }
    }

    /// `snapshot` is the text written: `job.snapshot`, or the same text with newline counts filled in since.
    private func endSave(_ job: SaveJob, snapshot: PieceTree, error: Error?) throws {
        let dest = job.dest
        if let error {
            if job.accessedDest { dest.stopAccessingSecurityScopedResource() }
            throw error
        }
        if dest != url {
            accessingURL?.stopAccessingSecurityScopedResource()
            accessingURL = job.accessedDest ? dest : nil
            url = dest
            presenter.url = dest
            startPresenting()
        }
        encoding = job.encoding
        diskStamp = DiskStamp(path: job.writeURL.path)
        baseFingerprint = FileFingerprint(path: job.writeURL.path)
        isMissingOnDisk = false
        hasExternalConflict = false
        buffer.markSaved(snapshot)
        rebaseOnSavedFile(job, snapshot: snapshot)
        NSDocumentController.shared.noteNewRecentDocumentURL(dest)
        onStateChange?()
    }

    /// PLAN 3.2: after saving a large document, re-clone the saved file and rebuild the tree as one run over the
    /// clone, so the session journal and later reads no longer depend on the old clone and the add buffer
    /// (`EditBuffer.rebase` keeps undo intact). Only when the file's bytes are exactly the text (UTF-8, no BOM),
    /// the text did not change during the save, and its newline counts are known (they carry over, no rescan).
    private func rebaseOnSavedFile(_ job: SaveJob, snapshot: PieceTree) {
        guard isLarge, job.encoding == .utf8, buffer.tree.isIdentical(to: snapshot), !Document.cloningDisabled,
              let counts = LineIndex.chunkCounts(sameTextAs: snapshot), let dir = Document.buffersDirectory() else { return }
        let dst = dir.appendingPathComponent(UUID().uuidString + ".orig").path
        do { try FileClone.clone(job.writeURL.path, to: dst) } catch { return }
        guard let src = try? ByteSource(path: dst), src.count == snapshot.byteCount else {
            unlink(dst)
            return
        }
        buffer.rebase(snapshot, to: PieceTree(original: src, add: snapshot.add, chunkNewlines: counts))
        for f in [clonePath, transcodedPath].compactMap({ $0 }) where ownedFiles.contains(f) {
            ContainerFiles.retire(f)
            ownedFiles.remove(f)
        }
        ownedFiles.insert(dst)
        clonePath = dst
        transcodedPath = nil
        isUncloned = false
        onChange?()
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
        guard let url, loadProgress == nil else { return }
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

    nonisolated static func buffersDirectory() -> URL? {
        let dir: URL
        if let o = buffersOverride {
            dir = o
        } else {
            guard let root = SessionPaths.root else { return nil }
            dir = root.appendingPathComponent("buffers", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Without a session (measurements, spikes, tests) nothing refers to container files across launches, so
    /// those left from a previous run are deleted. With a session, `SessionStore.load` keeps the ones it needs.
    static func cleanUpBuffers() {
        guard let dir = buffersDirectory(),
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for item in items where SessionStore.largeFileExtensions.contains(item.pathExtension) {
            try? FileManager.default.removeItem(at: item)
        }
    }
}

/// Clones, transcoded copies and add buffers that a document no longer uses (PLAN 9: clones pin disk space).
/// With a session they are deleted once no session generation references them (`SessionController`), since the
/// last manifest on disk may still need them for hot exit; without one they are deleted right away. A file that
/// is still mapped (undo history) stays readable after deletion.
@MainActor
enum ContainerFiles {
    static var sink: ((String) -> Void)?

    static func retire(_ path: String) {
        if let sink { sink(path) } else { unlink(path) }
    }
}

/// A fraction shared between a background job and the main thread.
final class SharedFraction: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0.0)
    func set(_ v: Double) { lock.withLock { $0 = v } }
    var value: Double { lock.withLock { $0 } }
}

/// Size and modification time, to tell real external changes from our own saves and metadata-only events.
struct DiskStamp: Equatable, Sendable {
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

    init(message: String, detail: String?) {
        self.init(message: message, detail: detail, offset: nil)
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
