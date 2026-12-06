import Darwin

/// Edits for `EditBuffer.apply`: sorted, non-overlapping ranges replaced by `arena[slices[i]]`.
public struct ReplacePlan: Sendable {
    public var ranges: [Range<Int>] = []
    public var arena: [UInt8] = []
    public var slices: [Range<Int>] = []
}

/// Result of Replace All (PLAN 3.8). Either way it is one undo step for the caller.
public enum ReplaceAllResult: Sendable {
    /// At most `maxEdits` matches: apply as piece edits (`EditBuffer.apply`).
    case edits(ReplacePlan)
    /// More: the replaced text was streamed into a new original (`path` in the output directory, nil when it is in
    /// memory) with newline counts known; the tree keeps the old tree's add buffer.
    case rewritten(PieceTree, count: Int, path: String?)
}

extension TextSearch {
    /// Replaces every match with `template` (PLAN 3.8): up to `maxEdits` matches become one transaction of piece
    /// edits; above that, the result is streamed to a new backing file in `outputDirectory` (memory when nil or
    /// when the document is small) and the caller resets the tree to it. Matches are searched in parallel chunks.
    /// `progress` gets the fraction of the document done (rewrite only). Nil if the task was cancelled. Count 0 is
    /// `.edits` with no ranges.
    public func replaceAll(in tree: PieceTree, with template: ReplacementTemplate, maxEdits: Int = 100_000,
                           outputDirectory: String?, workers: Int = ProcessInfoLite.activeCores,
                           progress: @escaping (Double) -> Void = { _ in })
        async throws(PCRE2Regex.Error) -> ReplaceAllResult? {
        do {
            if let plan = try await collect(tree, template, maxEdits: maxEdits, workers: workers) {
                return .edits(plan)
            }
            if Task.isCancelled { return nil }
            return try await rewrite(tree, template, outputDirectory: outputDirectory, workers: workers, progress: progress)
        } catch let e as PCRE2Regex.Error {
            throw e
        } catch {
            return nil
        }
    }

    // MARK: Piece edits

    private struct Collected: Sendable {
        var plan = ReplacePlan()
        var lastEnd: Int
    }

    /// The plan, or nil when there are more than `maxEdits` matches (or cancelled).
    private func collect(_ tree: PieceTree, _ template: ReplacementTemplate, maxEdits: Int, workers: Int) async throws -> ReplacePlan? {
        let starts = Self.chunkStarts(tree, size: chunkSize)
        var plan = ReplacePlan()
        var prevEnd = 0
        let ctx = Context(self)
        var tooMany = false
        let ok = try await Self.parallel(chunks: starts.count, workers: workers, { i in
            let hi = i + 1 < starts.count ? starts[i + 1] : tree.byteCount
            return try self.collectChunk(tree, from: starts[i], to: hi, template, limit: maxEdits, ctx: Context(self))
        }, ordered: { i, r in
            var r = r
            let hi = i + 1 < starts.count ? starts[i + 1] : tree.byteCount
            if prevEnd > starts[i] {
                guard let fixed = try self.collectChunk(tree, from: min(prevEnd, hi), to: hi, template, limit: maxEdits,
                                                        ctx: ctx) else { return false }
                r = fixed
            }
            let base = plan.arena.count
            plan.ranges.append(contentsOf: r.plan.ranges)
            plan.slices.append(contentsOf: r.plan.slices.map { ($0.lowerBound + base)..<($0.upperBound + base) })
            plan.arena.append(contentsOf: r.plan.arena)
            prevEnd = max(prevEnd, r.lastEnd)
            if plan.ranges.count > maxEdits { tooMany = true; return false }
            return true
        })
        return ok && !tooMany ? plan : nil
    }

    private func collectChunk(_ tree: PieceTree, from: Int, to: Int, _ template: ReplacementTemplate, limit: Int,
                              ctx: Context) throws(PCRE2Regex.Error) -> Collected? {
        var c = Collected(lastEnd: from)
        let upper = to == tree.byteCount ? to + 1 : to
        let finished = try scan(tree, starts: from..<upper, context: ctx, isCancelled: { Task.isCancelled }) { r, subject, winStart in
            let a = c.plan.arena.count
            if let k = template.constant { c.plan.arena.append(contentsOf: k) } else {
                template.expand(into: &c.plan.arena, subject: subject, matcher: ctx.matcher)
            }
            c.plan.ranges.append(r)
            c.plan.slices.append(a..<c.plan.arena.count)
            c.lastEnd = r.upperBound
            return c.plan.ranges.count <= limit
        }
        // Stopped by the limit: the caller sees more than `limit` edits and switches to the rewrite.
        if !finished && c.plan.ranges.count <= limit { return nil }
        return c
    }

    // MARK: Streamed rewrite

    private struct Transformed: Sendable {
        var bytes: [UInt8]
        var count: Int
        /// The document range the bytes replace: from the chunk start to max(chunk end, end of its last match).
        var end: Int
    }

    private func transformChunk(_ tree: PieceTree, from: Int, to: Int, _ template: ReplacementTemplate,
                                ctx: Context) throws(PCRE2Regex.Error) -> Transformed? {
        var out: [UInt8] = []
        out.reserveCapacity(to - from + 4096)
        var copied = from
        var n = 0
        func copy(_ r: Range<Int>) {
            tree.forEachChunk(in: r) { out.append(contentsOf: $0); return true }
        }
        let upper = to == tree.byteCount ? to + 1 : to
        let finished = try scan(tree, starts: from..<upper, context: ctx, isCancelled: { Task.isCancelled }) { r, subject, _ in
            if r.lowerBound > copied { copy(copied..<r.lowerBound) }
            if let k = template.constant { out.append(contentsOf: k) } else {
                template.expand(into: &out, subject: subject, matcher: ctx.matcher)
            }
            copied = r.upperBound
            n += 1
            return true
        }
        guard finished else { return nil }
        let end = max(to, copied)
        if end > copied { copy(copied..<end) }
        return Transformed(bytes: out, count: n, end: end)
    }

    private func rewrite(_ tree: PieceTree, _ template: ReplacementTemplate, outputDirectory: String?, workers: Int,
                         progress: @escaping (Double) -> Void) async throws -> ReplaceAllResult? {
        let starts = Self.chunkStarts(tree, size: streamChunkSize)
        let inMemory = outputDirectory == nil || tree.byteCount < ByteSource.smallFileLimit
        var sink = try OutputSink(directory: inMemory ? nil : outputDirectory)
        var prevEnd = 0
        var total = 0
        let ctx = Context(self)
        let docSize = max(1, tree.byteCount)
        let ok: Bool
        do {
            ok = try await Self.parallel(chunks: starts.count, workers: workers, maxAhead: 2 * workers, { i in
                let hi = i + 1 < starts.count ? starts[i + 1] : tree.byteCount
                return try self.transformChunk(tree, from: starts[i], to: hi, template, ctx: Context(self))
            }, ordered: { i, r in
                var r = r
                let hi = i + 1 < starts.count ? starts[i + 1] : tree.byteCount
                if prevEnd > starts[i] {
                    if prevEnd >= hi { return true }          // swallowed whole by the previous chunk's last match
                    guard let fixed = try self.transformChunk(tree, from: prevEnd, to: hi, template, ctx: ctx) else { return false }
                    r = fixed
                }
                try sink.write(r.bytes)
                total += r.count
                prevEnd = r.end
                progress(Double(r.end) / Double(docSize))
                return true
            })
        } catch {
            sink.discard()
            throw error
        }
        guard ok else { sink.discard(); return nil }
        let (source, counts, path) = try sink.finish()
        let newTree = PieceTree(original: source, add: tree.add, chunkNewlines: counts)
        return .rewritten(newTree, count: total, path: path)
    }
}

/// Where a rewrite streams to: a new file (fsynced, then mapped) or memory. Newline counts per line-index chunk
/// are taken while writing, so the new tree needs no index scan.
private struct OutputSink {
    let path: String?
    private let fd: Int32
    private var memory: [UInt8] = []
    private var counts: [UInt32] = []
    private var fill = 0
    private var current: UInt32 = 0

    init(directory: String?) throws {
        guard let directory else { path = nil; fd = -1; return }
        var name = Array("\(directory)/replace-XXXXXXXX.orig".utf8CString)
        let fd = name.withUnsafeMutableBufferPointer { mkstemps($0.baseAddress!, 5) }
        guard fd >= 0 else { throw SystemError(code: errno) }
        path = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        self.fd = fd
    }

    mutating func write(_ bytes: [UInt8]) throws {
        bytes.withUnsafeBytes { b in
            var o = 0
            while o < b.count {
                let n = min(b.count - o, LineIndex.chunkSize - fill)
                current += UInt32(countNewlines(b.baseAddress! + o, n))
                fill += n
                o += n
                if fill == LineIndex.chunkSize { counts.append(current); current = 0; fill = 0 }
            }
        }
        if fd < 0 { memory.append(contentsOf: bytes); return }
        try bytes.withUnsafeBytes { b in
            var o = 0
            while o < b.count {
                let n = Darwin.write(fd, b.baseAddress! + o, b.count - o)
                if n < 0 { if errno == EINTR { continue }; throw SystemError(code: errno) }
                o += n
            }
        }
    }

    mutating func finish() throws -> (ByteSource, [UInt32], String?) {
        if fill > 0 { counts.append(current) }
        guard let path else { return (ByteSource(bytes: memory), counts, nil) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { let e = errno; unlink(path); throw SystemError(code: e) }
        do {
            let src = try ByteSource(path: path, forceMap: true)
            return (src, counts, path)
        } catch {
            unlink(path)
            throw error
        }
    }

    func discard() {
        guard let path else { return }
        close(fd)
        unlink(path)
    }
}

extension TextSearch {
    /// The replacement text for the match that is exactly `range` (Replace on the current selection), or nil if
    /// `range` is not a match.
    public func replacement(for range: Range<Int>, in tree: PieceTree, with template: ReplacementTemplate)
        throws(PCRE2Regex.Error) -> [UInt8]? {
        let ctx = Context(self)
        var out: [UInt8]?
        try scan(tree, starts: range.lowerBound..<(range.lowerBound + 1), context: ctx) { r, subject, _ in
            guard r == range else { return false }
            var bytes: [UInt8] = []
            if let k = template.constant { bytes = k } else { template.expand(into: &bytes, subject: subject, matcher: ctx.matcher) }
            out = bytes
            return false
        }
        return out
    }
}
