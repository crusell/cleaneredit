import Darwin

/// Matches in one file (PLAN 3.11): byte ranges and the 0-based line of each match start. Previews are built by
/// the UI for visible rows only (PLAN 3.12).
public struct FileMatches: Sendable {
    /// Index into the `PathList` that was searched.
    public let file: Int
    public let ranges: [Range<Int>]
    public let lines: [Int]
    /// Searched from an open buffer (unsaved edits count), not from the file.
    public let fromBuffer: Bool
    /// The file had more matches than the per-file limit.
    public let truncated: Bool
}

/// Find in files (PLAN 3.11): every file of the folder index is searched in parallel on a bounded task group,
/// each mapped read-only (clean, reclaimable pages); files that are open are searched from their buffers instead,
/// so unsaved edits count. Results stream in path order and the search is cancelable.
public enum FindInFiles {
    public struct Options: Sendable {
        /// Skip files at or above the large-file threshold (PLAN 3.11: an option, off by default).
        public var skipLargeFiles = false
        public var perFileLimit = 10_000
        /// The search stops once this many matches are found (results stay compact).
        public var totalLimit = 200_000
        public var workers = ProcessInfoLite.activeCores
        public init() {}
    }

    public struct Summary: Sendable, Equatable {
        public var filesSearched = 0
        public var filesMatched = 0
        public var matches = 0
        /// Files with a NUL byte in their first 8 KB (binary, or UTF-16).
        public var skippedBinary = 0
        public var skippedLarge = 0
        public var unreadable = 0
        public var limitReached = false
        public var cancelled = false
        public init() {}
    }

    static let batchSize = 64
    static let sniffLength = 8192

    /// Searches `files` (relative to `root`). `buffers` maps relative paths of open documents to their text.
    /// `onResults` gets each batch's matches in path order, on the calling task.
    public static func run(_ search: TextSearch, root: String, files: PathList, buffers: [String: PieceTree] = [:],
                           options: Options = Options(),
                           onResults: ([FileMatches]) -> Void) async throws(PCRE2Regex.Error) -> Summary {
        let n = files.count
        let batches = (n + batchSize - 1) / batchSize
        var byIndex: [Int: PieceTree] = [:]
        for (rel, tree) in buffers {
            let (found, i) = files.find(Array(rel.utf8))
            if found { byIndex[i] = tree }
        }
        let open = byIndex
        var summary = Summary()
        let limit = options.totalLimit
        do {
            let ok = try await TextSearch.parallel(chunks: batches, workers: options.workers, maxAhead: 2 * options.workers, { b in
                try searchBatch(search, root: root, files: files, range: (b * batchSize)..<min(n, (b + 1) * batchSize),
                                buffers: open, options: options)
            }, ordered: { _, r in
                summary.filesSearched += r.summary.filesSearched
                summary.skippedBinary += r.summary.skippedBinary
                summary.skippedLarge += r.summary.skippedLarge
                summary.unreadable += r.summary.unreadable
                var out = r.matches
                var room = limit - summary.matches
                for k in out.indices {
                    if out[k].ranges.count > room {
                        let m = out[k]
                        out[k] = FileMatches(file: m.file, ranges: Array(m.ranges.prefix(room)), lines: Array(m.lines.prefix(room)),
                                             fromBuffer: m.fromBuffer, truncated: true)
                        out.removeSubrange((k + 1)...)
                        summary.limitReached = true
                        room = 0
                        break
                    }
                    room -= out[k].ranges.count
                }
                out.removeAll { $0.ranges.isEmpty }
                summary.filesMatched += out.count
                summary.matches += out.reduce(0) { $0 + $1.ranges.count }
                if !out.isEmpty { onResults(out) }
                return !summary.limitReached
            })
            if !ok && !summary.limitReached { summary.cancelled = true }
        } catch let e as PCRE2Regex.Error {
            throw e
        } catch {
            summary.cancelled = true
        }
        return summary
    }

    struct BatchResult: Sendable {
        var matches: [FileMatches] = []
        var summary = Summary()
    }

    static func searchBatch(_ search: TextSearch, root: String, files: PathList, range: Range<Int>,
                            buffers: [Int: PieceTree], options: Options) throws(PCRE2Regex.Error) -> BatchResult? {
        var out = BatchResult()
        let ctx = TextSearch.Context(search)
        // Few allocations per file (they fragment malloc when made on many threads): files below the large-file
        // threshold are read into one reused buffer, the path is built in a reused C string, and matches collect in
        // reused arrays and are copied out at their exact size.
        var buffer = ReadBuffer()
        defer { buffer.free() }
        var cpath: [CChar] = Array(root.utf8CString.dropLast()) + [47]
        let rootLength = cpath.count
        var scratch = Scratch()
        for i in range {
            if Task.isCancelled { return nil }
            if let tree = buffers[i] {
                out.summary.filesSearched += 1
                if let m = try matches(search, tree, file: i, fromBuffer: true, ctx: ctx, limit: options.perFileLimit,
                                       scratch: &scratch) {
                    out.matches.append(m)
                }
                continue
            }
            cpath.removeSubrange(rootLength...)
            files.withPath(i) { p in for b in p { cpath.append(CChar(bitPattern: b)) } }
            cpath.append(0)
            let fd = open(cpath, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { out.summary.unreadable += 1; continue }
            var st = stat()
            guard fstat(fd, &st) == 0 else { close(fd); out.summary.unreadable += 1; continue }
            let size = Int(st.st_size)
            var mapped: ByteSource?
            let bytes: UnsafeRawBufferPointer
            if size == 0 {
                close(fd)
                out.summary.filesSearched += 1
                continue
            } else if size < ByteSource.smallFileLimit {
                let n = buffer.read(fd, size)
                close(fd)
                guard n > 0 else { out.summary.unreadable += 1; continue }
                bytes = UnsafeRawBufferPointer(start: buffer.base, count: n)
            } else {
                close(fd)
                if options.skipLargeFiles { out.summary.skippedLarge += 1; continue }
                do throws(SystemError) { mapped = try ByteSource(path: String(decoding: cpath.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self), forceMap: true) } catch {
                    out.summary.unreadable += 1
                    continue
                }
                bytes = mapped!.bytes
            }
            if memchr(bytes.baseAddress!, 0, min(sniffLength, bytes.count)) != nil { out.summary.skippedBinary += 1; continue }
            out.summary.filesSearched += 1
            // A literal search of a file read into the buffer scans it in place: no window copies (the buffer is
            // ours, so a case-insensitive search folds it in place; only offsets and lines are kept).
            if case .literal(let lit) = search.engine, mapped == nil {
                if let m = literalMatches(lit, buffer.base!, bytes.count, file: i, limit: options.perFileLimit, scratch: &scratch) {
                    out.matches.append(m)
                }
                continue
            }
            let src = mapped ?? ByteSource(borrowing: bytes)
            if let m = try matches(search, PieceTree(original: src), file: i, fromBuffer: false, ctx: ctx,
                                   limit: options.perFileLimit, scratch: &scratch) {
                out.matches.append(m)
            }
        }
        return out
    }

    /// Reused per batch: one file's matches before they are copied out at their exact size.
    struct Scratch {
        var ranges: [Range<Int>] = []
        var lines: [Int] = []

        mutating func take(file: Int, fromBuffer: Bool, truncated: Bool) -> FileMatches? {
            defer { ranges.removeAll(keepingCapacity: true); lines.removeAll(keepingCapacity: true) }
            return ranges.isEmpty ? nil : FileMatches(file: file, ranges: Array(ranges), lines: Array(lines),
                                                       fromBuffer: fromBuffer, truncated: truncated)
        }
    }

    /// Literal matches in `count` bytes at `p` (folded in place when case-insensitive), with their lines.
    static func literalMatches(_ lit: LiteralSearch, _ p: UnsafeMutableRawPointer, _ count: Int, file: Int,
                               limit: Int, scratch: inout Scratch) -> FileMatches? {
        if !lit.caseSensitive {
            for k in 0..<count { p.storeBytes(of: LiteralSearch.fold(p.load(fromByteOffset: k, as: UInt8.self)), toByteOffset: k, as: UInt8.self) }
        }
        var line = 0
        var counted = 0
        var truncated = false
        let n = lit.needle.count
        lit.forEachMatch(p, count) { at in
            if scratch.ranges.count == limit { truncated = true; return false }
            line += countNewlines(p + counted, at - counted)
            counted = at
            scratch.ranges.append(at..<(at + n))
            scratch.lines.append(line)
            return true
        }
        return scratch.take(file: file, fromBuffer: false, truncated: truncated)
    }

    /// Matches in one text with the line of each, or nil when there are none.
    static func matches(_ search: TextSearch, _ tree: PieceTree, file: Int, fromBuffer: Bool, ctx: TextSearch.Context,
                        limit: Int, scratch: inout Scratch) throws(PCRE2Regex.Error) -> FileMatches? {
        var line = 0
        var counted = 0
        var truncated = false
        try search.scan(tree, starts: 0..<(tree.byteCount + 1), context: ctx, isCancelled: { Task.isCancelled }) { r, _, _ in
            if scratch.ranges.count == limit { truncated = true; return false }
            tree.forEachChunk(in: counted..<r.lowerBound) { c in line += countNewlines(c); return true }
            counted = r.lowerBound
            scratch.ranges.append(r)
            scratch.lines.append(line)
            return true
        }
        return scratch.take(file: file, fromBuffer: fromBuffer, truncated: truncated)
    }
}

/// A growing read buffer reused across files. Mapped pages, not malloc: buffers allocated on worker threads and
/// freed later leave fragmented malloc regions behind (Phase 4, `PageBuffer`).
struct ReadBuffer {
    private(set) var base: UnsafeMutableRawPointer?
    private var capacity = 0

    /// Reads up to `size` bytes of `fd` from the start; returns how many (0 on error).
    mutating func read(_ fd: Int32, _ size: Int) -> Int {
        if size > capacity {
            free()
            let page = Int(getpagesize())
            let want = (max(size, 1 << 20) + page - 1) / page * page
            guard let p = mmap(nil, want, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), p != MAP_FAILED else { return 0 }
            base = p
            capacity = want
        }
        var done = 0
        while done < size {
            let n = pread(fd, base! + done, size - done, off_t(done))
            if n < 0 { return 0 }
            if n == 0 { break }
            done += n
        }
        return done
    }

    mutating func free() {
        if let base { munmap(base, capacity) }
        base = nil
        capacity = 0
    }
}
