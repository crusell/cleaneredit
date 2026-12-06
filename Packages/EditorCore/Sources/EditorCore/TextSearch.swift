import CPCRE2
import Darwin

/// What the find bar searches for.
public struct SearchQuery: Sendable, Equatable {
    public var pattern: String
    public var isRegex: Bool
    public var caseSensitive: Bool

    public init(_ pattern: String, isRegex: Bool = false, caseSensitive: Bool = true) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
    }
}

/// Literal or PCRE2 search over a piece tree (PLAN 3.8).
///
/// - Sequential scans run over windows of `segment` bytes. A regex window extends `overlap` bytes past the last
///   allowed match start and starts up to the pattern's lookbehind before the first; it is matched in PCRE2
///   partial-hard mode, so a match that runs into the window's end grows the window (up to `maxOverlap`) instead of
///   being cut. Results are therefore the same however the text is split, which makes chunks independent.
/// - Whole-document work (count, all matches, replace all) splits the text into chunks searched in parallel on a
///   bounded task group, then fixes the rare match that crosses a chunk boundary by rescanning the next chunk from
///   its end. Results stream per chunk; everything is cancellable.
/// - Unedited regions are matched in place in the mapping (pieces of one source are contiguous); edited regions
///   are copied into a per-task scratch buffer.
public final class TextSearch: @unchecked Sendable {
    public enum Engine: Sendable {
        case literal(LiteralSearch)
        case regex(PCRE2Regex)
    }

    public let query: SearchQuery
    public let engine: Engine

    /// Window sizes; tests make them small to exercise window and chunk edges.
    let segment: Int
    let overlap: Int
    let maxOverlap: Int
    /// Chunk size of parallel whole-document work, and of the streamed replace-all rewrite.
    let chunkSize: Int
    let streamChunkSize: Int
    /// Highlighting runs on the main thread per frame: a tight match limit keeps a pathological pattern from
    /// stalling it (the find bar's own search reports "too expensive" with the normal limit).
    static let highlightMatchLimit: UInt32 = 50_000
    /// Highlighting also stops growing a window early: the match limit does not bound a simple repeat such as
    /// `[^"]*`, which would otherwise grow every visible segment's window to `maxOverlap` on each frame.
    static let highlightMaxOverlap = 16 << 10

    /// Nil for an empty pattern. Throws for an invalid regex.
    public convenience init?(_ query: SearchQuery) throws(PCRE2Regex.Error) {
        try self.init(query, segment: 4 << 20, overlap: 64 << 10, maxOverlap: 16 << 20, chunkSize: 4 << 20,
                      streamChunkSize: 512 << 10)
    }

    init?(_ query: SearchQuery, segment: Int, overlap: Int, maxOverlap: Int, chunkSize: Int,
          streamChunkSize: Int) throws(PCRE2Regex.Error) {
        guard !query.pattern.isEmpty else { return nil }
        self.query = query
        self.segment = segment
        self.overlap = overlap
        self.maxOverlap = maxOverlap
        self.chunkSize = chunkSize
        self.streamChunkSize = streamChunkSize
        if query.isRegex {
            var options: PCRE2Regex.Options = [.multiline]
            if !query.caseSensitive { options.insert(.caseInsensitive) }
            engine = .regex(try PCRE2Regex(query.pattern, options: options))
        } else {
            engine = .literal(LiteralSearch(query.pattern, caseSensitive: query.caseSensitive))
        }
    }

    public convenience init?(_ pattern: String, regex: Bool = false, caseSensitive: Bool = true) throws(PCRE2Regex.Error) {
        try self.init(SearchQuery(pattern, isRegex: regex, caseSensitive: caseSensitive))
    }

    public var isRegex: Bool { if case .regex = engine { return true } else { return false } }

    /// Per-task state: a PCRE2 matcher and a scratch buffer for windows of edited text.
    public final class Context {
        let matcher: PCRE2Matcher?
        var scratch: [UInt8] = []

        public init(_ search: TextSearch, matchLimit: UInt32? = nil) {
            if case .regex(let re) = search.engine { matcher = re.makeMatcher(matchLimit: matchLimit) } else { matcher = nil }
        }
    }

    // MARK: Sequential scanning

    /// Calls `body` with each non-overlapping match whose start lies in `starts` (and at the end of the document if
    /// `starts` reaches it), in order, until it returns false. `body` also gets the window holding the match and
    /// the window's document offset, for group expansion. Returns false if stopped by `body` or `isCancelled`.
    @discardableResult
    public func scan(_ tree: PieceTree, starts: Range<Int>, context ctx: Context, overlap: Int? = nil,
                     maxOverlap: Int? = nil, isCancelled: () -> Bool = { false },
                     _ body: (Range<Int>, UnsafeRawBufferPointer, Int) -> Bool) throws(PCRE2Regex.Error) -> Bool {
        let docEnd = tree.byteCount
        let r = starts.clamped(to: 0..<docEnd)
        switch engine {
        case .literal(let lit):
            let n = lit.needle.count
            guard r.count > 0 else { return true }
            let bytesEnd = min(docEnd, r.upperBound + n - 1)
            var stopped = false
            lit.scan(tree, r.lowerBound..<bytesEnd, onWindow: {
                if isCancelled() { stopped = true }
                return !stopped
            }) { s in
                guard s < r.upperBound else { return false }
                if !body(s..<(s + n), UnsafeRawBufferPointer(start: nil, count: 0), 0) { stopped = true; return false }
                return true
            }
            return !stopped
        case .regex(let re):
            return try scanRegex(tree, r, starts.upperBound >= docEnd, re, ctx.matcher!,
                                 &ctx.scratch, overlap ?? self.overlap, maxOverlap ?? self.maxOverlap, isCancelled, body)
        }
    }

    private enum WindowOutcome { case done, grow, stop }

    private func scanRegex(_ tree: PieceTree, _ starts: Range<Int>, _ includeEnd: Bool, _ re: PCRE2Regex,
                           _ m: PCRE2Matcher, _ scratch: inout [UInt8], _ overlap: Int, _ maxOverlap: Int,
                           _ isCancelled: () -> Bool,
                           _ body: (Range<Int>, UnsafeRawBufferPointer, Int) -> Bool) throws(PCRE2Regex.Error) -> Bool {
        let docEnd = tree.byteCount
        // Exclusive bound on match starts; an empty match at the very end counts when the range reaches it.
        let acceptEnd = includeEnd ? docEnd + 1 : starts.upperBound
        let lookbehind = max(16, re.lookbehindBytes)
        var pos = starts.lowerBound
        var afterEmpty = false
        while pos < acceptEnd {
            if isCancelled() { return false }
            let snapped = Self.snapForward(tree, pos + segment)
            let segEnd = snapped >= docEnd ? acceptEnd : min(acceptEnd, snapped)
            var extra = overlap
            var partialAllowed = true
            window: while true {
                let winStart = UTF8Util.codePointStart(at: max(0, pos - lookbehind), lower: 0) { tree.byte(at: $0) }
                let subjEnd = Self.snapForward(tree, min(segEnd, docEnd) + extra)
                let partial = partialAllowed && subjEnd < docEnd
                var outcome = WindowOutcome.done
                var thrown: PCRE2Regex.Error?
                Self.withContiguous(tree, winStart..<subjEnd, &scratch) { subject in
                    var p = pos - winStart
                    do throws(PCRE2Regex.Error) {
                        while true {
                            var opts: UInt32 = partial ? PCRE2Matcher.partialHard : 0
                            if afterEmpty { opts |= PCRE2Matcher.notEmptyAtStartAnchored }
                            switch try m.match(subject, from: p, options: opts) {
                            case .match(let mr):
                                let s = mr.lowerBound + winStart, e = mr.upperBound + winStart
                                if s >= segEnd { pos = max(pos, segEnd); return }
                                if !body(s..<e, subject, winStart) { outcome = .stop; return }
                                p = mr.upperBound
                                pos = e
                                afterEmpty = s == e
                            case .partial(let ps):
                                if ps + winStart >= segEnd { pos = max(pos, segEnd); return }
                                outcome = .grow
                                return
                            case .none:
                                if afterEmpty {
                                    afterEmpty = false
                                    p = PCRE2Matcher.advance(subject, p)
                                    pos = p + winStart
                                    if pos >= segEnd || p > subject.count { pos = max(pos, segEnd); return }
                                } else {
                                    pos = max(pos, segEnd)
                                    return
                                }
                            }
                        }
                    } catch {
                        thrown = error
                    }
                }
                if let thrown { throw thrown }
                switch outcome {
                case .stop: return false
                case .done: break window
                case .grow:
                    extra *= 4
                    if extra > maxOverlap { partialAllowed = false }
                }
            }
        }
        return true
    }

    /// `offset` moved forward to a code point start, and past the LF of a CR LF: window and chunk edges never split
    /// a character or a line break (PCRE2 would otherwise try a match between CR and LF, as it never does itself).
    static func snapForward(_ tree: PieceTree, _ offset: Int) -> Int {
        var o = min(offset, tree.byteCount)
        var k = 0
        while o < tree.byteCount, k < 3, UTF8Util.isContinuation(tree.byte(at: o)) { o += 1; k += 1 }
        if o > 0, o < tree.byteCount, tree.byte(at: o) == 10, tree.byte(at: o - 1) == 13 { o += 1 }
        return o
    }

    /// Calls `body` with `range` as one buffer: in place when its pieces are contiguous in memory (an unedited
    /// region of a mapped or in-memory original), else copied into `scratch`.
    static func withContiguous(_ tree: PieceTree, _ range: Range<Int>, _ scratch: inout [UInt8],
                               _ body: (UnsafeRawBufferPointer) -> Void) {
        var start: UnsafeRawPointer?
        var end: UnsafeRawPointer?
        var contiguous = true
        tree.forEachChunk(in: range) { c in
            if start == nil { start = c.baseAddress; end = c.baseAddress! + c.count; return true }
            if c.baseAddress == end { end = c.baseAddress! + c.count; return true }
            contiguous = false
            return false
        }
        if contiguous {
            body(UnsafeRawBufferPointer(start: start, count: range.count))
            return
        }
        if scratch.count < range.count { scratch = [UInt8](repeating: 0, count: range.count) }
        scratch.withUnsafeMutableBytes { dst in
            var len = 0
            tree.forEachChunk(in: range) { c in
                dst.baseAddress!.advanced(by: len).copyMemory(from: c.baseAddress!, byteCount: c.count)
                len += c.count
                return true
            }
            body(UnsafeRawBufferPointer(start: dst.baseAddress, count: range.count))
        }
    }

    // MARK: Interactive

    /// First match at or after `offset`; with `wrap`, continues from the start of the document. Searches outward
    /// from the cursor window by window, so a near match returns at once (PLAN 3.8).
    public func next(in tree: PieceTree, from offset: Int, wrap: Bool = true,
                     isCancelled: () -> Bool = { false }) throws(PCRE2Regex.Error) -> Range<Int>? {
        if case .literal(let lit) = engine { return lit.next(in: tree, from: offset, wrap: wrap) }
        let ctx = Context(self)
        let o = min(max(offset, 0), tree.byteCount)
        if let r = try first(tree, o..<tree.byteCount, includeEnd: true, ctx, isCancelled) { return r }
        guard wrap, o > 0 else { return nil }
        return try first(tree, 0..<o, includeEnd: false, ctx, isCancelled)
    }

    private func first(_ tree: PieceTree, _ starts: Range<Int>, includeEnd: Bool, _ ctx: Context,
                       _ isCancelled: () -> Bool) throws(PCRE2Regex.Error) -> Range<Int>? {
        var hit: Range<Int>?
        let upper = includeEnd ? max(starts.upperBound, tree.byteCount) : starts.upperBound
        try scan(tree, starts: starts.lowerBound..<upper, context: ctx, isCancelled: isCancelled) { r, _, _ in
            hit = r
            return false
        }
        if !includeEnd, let h = hit, h.lowerBound >= starts.upperBound { return nil }
        return hit
    }

    /// Last match ending at or before `offset`; with `wrap`, continues from the end of the document. Scans windows
    /// that grow backwards from the cursor.
    public func previous(in tree: PieceTree, before offset: Int, wrap: Bool = true,
                         isCancelled: () -> Bool = { false }) throws(PCRE2Regex.Error) -> Range<Int>? {
        if case .literal(let lit) = engine { return lit.previous(in: tree, before: offset, wrap: wrap) }
        let ctx = Context(self)
        let o = min(max(offset, 0), tree.byteCount)
        if let r = try last(tree, from: 0, to: o, ctx, isCancelled) { return r }
        guard wrap else { return nil }
        return try last(tree, from: o, to: tree.byteCount, ctx, isCancelled)
    }

    /// Last match starting in `[lower, upper)` that ends at or before `upper`, from windows growing backwards.
    private func last(_ tree: PieceTree, from lower: Int, to upper: Int, _ ctx: Context,
                      _ isCancelled: () -> Bool) throws(PCRE2Regex.Error) -> Range<Int>? {
        var size = 1 << 16
        var start = upper
        // Each window scans only the starts not scanned yet, so a far (or no) match costs one pass, not a quadratic
        // number of rescans.
        var end = upper == tree.byteCount ? upper + 1 : upper
        repeat {
            start = max(lower, start - size)
            var found: Range<Int>?
            try scan(tree, starts: start..<end, context: ctx, isCancelled: isCancelled) { r, _, _ in
                if r.upperBound <= upper { found = r }
                return true
            }
            if let found { return found }
            end = start
            size = min(size * 4, segment)
        } while start > lower && !isCancelled()
        return nil
    }

    /// Matches whose start lies in each of `ranges` (visible segments, PLAN 3.8: highlights for visible lines only),
    /// at most `limit` per range. Nil when the pattern is too expensive for interactive use.
    public func matches(in tree: PieceTree, ranges: [Range<Int>], limit: Int = 1000) -> [[Range<Int>]]? {
        let ctx = Context(self, matchLimit: Self.highlightMatchLimit)
        var out: [[Range<Int>]] = []
        out.reserveCapacity(ranges.count)
        do {
            for r in ranges {
                var ms: [Range<Int>] = []
                try scan(tree, starts: r, context: ctx, overlap: 256, maxOverlap: Self.highlightMaxOverlap) { m, _, _ in
                    ms.append(m)
                    return ms.count < limit
                }
                out.append(ms)
            }
        } catch {
            return nil
        }
        return out
    }

    // MARK: Whole document, in parallel

    /// Chunk boundaries of `tree` for parallel work (code point aligned).
    static func chunkStarts(_ tree: PieceTree, size: Int) -> [Int] {
        var out = [0]
        var o = size
        while o < tree.byteCount {
            let s = snapForward(tree, o)
            if s < tree.byteCount, s > out.last! { out.append(s) }
            o += size
        }
        return out
    }

    /// End of chunk `i` (the next chunk's start, or the document end).
    static func chunkEnd(_ starts: [Int], _ i: Int, _ tree: PieceTree) -> Int {
        i + 1 < starts.count ? starts[i + 1] : tree.byteCount
    }

    /// Exclusive bound on match starts for a chunk ending at `to`: past the document end for the last chunk, so an
    /// empty match there counts.
    static func startsBound(_ to: Int, _ tree: PieceTree) -> Int { to == tree.byteCount ? to + 1 : to }

    struct ChunkResult: Sendable {
        var count = 0
        /// End of the chunk's last match (where the next chunk's matches may start), and the chunk's start.
        var lastEnd: Int
        var matches: [Range<Int>]?
    }

    /// Matches starting in `[from, to)` (plus the document end for the last chunk), counted, optionally kept.
    func chunk(_ tree: PieceTree, from: Int, to: Int, keep: Bool, keepLimit: Int, ctx: Context,
               isCancelled: () -> Bool) throws(PCRE2Regex.Error) -> ChunkResult? {
        var res = ChunkResult(lastEnd: from, matches: keep ? [] : nil)
        let upper = Self.startsBound(to, tree)
        let finished = try scan(tree, starts: from..<upper, context: ctx, isCancelled: isCancelled) { r, _, _ in
            res.count += 1
            res.lastEnd = r.upperBound
            if keep {
                res.matches!.append(r)
                if res.matches!.count > keepLimit { return false }
            }
            return true
        }
        if !finished, !(keep && res.matches!.count > keepLimit) { return nil }
        return res
    }

    /// Runs `work(chunkIndex)` for every chunk on a bounded task group, starting with the chunk at `first`, and
    /// hands results to `ordered` in document order. At most `maxAhead` chunks are started past the next one
    /// `ordered` waits for, which bounds memory when results are large. False if cancelled or stopped.
    static func parallel<R: Sendable>(chunks: Int, first: Int = 0, workers: Int, maxAhead: Int = .max,
                                      _ work: @escaping @Sendable (Int) async throws -> R?,
                                      unordered: (Int, R) -> Void = { _, _ in },
                                      ordered: (Int, R) throws -> Bool) async throws -> Bool {
        guard chunks > 0 else { return true }
        let order = (0..<chunks).map { (first + $0) % chunks }
        return try await withThrowingTaskGroup(of: (Int, R?).self, returning: Bool.self) { group in
            var started = 0, running = 0, nextOrdered = 0
            var pending: [Int: R] = [:]
            func topUp() {
                while running < max(1, workers), started < chunks, !Task.isCancelled,
                      started - nextOrdered < max(maxAhead, workers) {
                    let i = order[started]
                    started += 1
                    running += 1
                    group.addTask { (i, try await work(i)) }
                }
            }
            topUp()
            while let (i, r) = try await group.next() {
                running -= 1
                guard let r else { group.cancelAll(); return false }
                unordered(i, r)
                pending[i] = r
                while let r = pending.removeValue(forKey: nextOrdered) {
                    guard try ordered(nextOrdered, r) else { group.cancelAll(); return false }
                    nextOrdered += 1
                }
                topUp()
            }
            return !Task.isCancelled && nextOrdered == chunks
        }
    }

    /// Number of non-overlapping matches, counted in parallel chunks (PLAN 3.8, 3.12). `progress` gets the running
    /// total as chunks finish ("N+" until done; a match crossing a chunk boundary is corrected at the end). Nil if
    /// the task was cancelled.
    public func count(in tree: PieceTree, from cursor: Int = 0, workers: Int = ProcessInfoLite.activeCores,
                      progress: @escaping (Int) -> Void = { _ in }) async throws(PCRE2Regex.Error) -> Int? {
        let starts = Self.chunkStarts(tree, size: chunkSize)
        let first = starts.lastIndex { $0 <= cursor } ?? 0
        var running = 0
        var total = 0
        var prevEnd = 0
        let ctx = Context(self)
        do {
            let ok = try await Self.parallel(chunks: starts.count, first: first, workers: workers, { i in
                let lo = starts[i], hi = Self.chunkEnd(starts, i, tree)
                return try self.chunk(tree, from: lo, to: hi, keep: false, keepLimit: 0, ctx: Context(self),
                                      isCancelled: { Task.isCancelled })
            }, unordered: { _, r in
                running += r.count
                progress(running)
            }, ordered: { i, r in
                var r = r
                let lo = starts[i], hi = Self.chunkEnd(starts, i, tree)
                if prevEnd > lo {                // the previous chunk's last match ran into this one
                    guard let fixed = try self.chunk(tree, from: min(prevEnd, hi), to: hi, keep: false, keepLimit: 0, ctx: ctx,
                                                     isCancelled: { Task.isCancelled }) else { return false }
                    r = fixed
                }
                total += r.count
                prevEnd = max(r.lastEnd, prevEnd)
                return true
            })
            return ok ? total : nil
        } catch let e as PCRE2Regex.Error {
            throw e
        } catch {
            return nil
        }
    }

    /// All matches in document order, at most `limit` (nil when there are more, or when cancelled).
    public func allMatches(in tree: PieceTree, limit: Int, workers: Int = ProcessInfoLite.activeCores)
        async throws(PCRE2Regex.Error) -> [Range<Int>]? {
        let starts = Self.chunkStarts(tree, size: chunkSize)
        var out: [Range<Int>] = []
        var prevEnd = 0
        let ctx = Context(self)
        do {
            let ok = try await Self.parallel(chunks: starts.count, workers: workers, { i in
                let lo = starts[i], hi = Self.chunkEnd(starts, i, tree)
                return try self.chunk(tree, from: lo, to: hi, keep: true, keepLimit: limit, ctx: Context(self),
                                      isCancelled: { Task.isCancelled })
            }, ordered: { i, r in
                var r = r
                let lo = starts[i], hi = Self.chunkEnd(starts, i, tree)
                if prevEnd > lo {
                    guard let fixed = try self.chunk(tree, from: min(prevEnd, hi), to: hi, keep: true, keepLimit: limit, ctx: ctx,
                                                     isCancelled: { Task.isCancelled }) else { return false }
                    r = fixed
                }
                out.append(contentsOf: r.matches!)
                prevEnd = max(r.lastEnd, prevEnd)
                return out.count <= limit
            })
            return ok && out.count <= limit ? out : nil
        } catch let e as PCRE2Regex.Error {
            throw e
        } catch {
            return nil
        }
    }
}
