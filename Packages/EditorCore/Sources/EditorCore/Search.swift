import Darwin

/// Literal search (PLAN 3.8): `memmem` over windows of the piece tree. Each window is copied into one reused
/// buffer (folded to ASCII lower case for case-insensitive search) with `needle.count - 1` bytes of overlap, so
/// matches that straddle pieces are found. Matches never overlap.
public struct LiteralSearch: Sendable {
    public let needle: [UInt8]
    public let caseSensitive: Bool
    static let windowSize = 1 << 20

    public init(_ needle: [UInt8], caseSensitive: Bool = true) {
        self.caseSensitive = caseSensitive
        self.needle = caseSensitive ? needle : needle.map(Self.fold)
    }

    public init(_ needle: String, caseSensitive: Bool = true) { self.init(Array(needle.utf8), caseSensitive: caseSensitive) }

    @inline(__always) static func fold(_ b: UInt8) -> UInt8 { b &- 65 < 26 ? b | 0x20 : b }

    /// First match at or after `offset`; with `wrap`, continues from the start of the document.
    public func next(in tree: PieceTree, from offset: Int, wrap: Bool = true) -> Range<Int>? {
        guard !needle.isEmpty else { return nil }
        let o = min(max(offset, 0), tree.byteCount)
        if let s = first(in: tree, o..<tree.byteCount) { return s..<(s + needle.count) }
        guard wrap, let s = first(in: tree, 0..<min(tree.byteCount, o + needle.count - 1)) else { return nil }
        return s..<(s + needle.count)
    }

    /// Last match ending at or before `offset`; with `wrap`, continues from the end of the document.
    public func previous(in tree: PieceTree, before offset: Int, wrap: Bool = true) -> Range<Int>? {
        guard !needle.isEmpty else { return nil }
        let o = min(max(offset, 0), tree.byteCount)
        if let s = last(in: tree, 0..<o) { return s..<(s + needle.count) }
        guard wrap, let s = last(in: tree, max(0, o - needle.count + 1)..<tree.byteCount) else { return nil }
        return s..<(s + needle.count)
    }

    /// Non-overlapping matches inside `range`, at most `limit` (visible-range highlights).
    public func matches(in tree: PieceTree, range: Range<Int>, limit: Int = .max) -> [Range<Int>] {
        var out: [Range<Int>] = []
        scan(tree, range.clamped(to: 0..<tree.byteCount)) { s in
            out.append(s..<(s + needle.count))
            return out.count < limit
        }
        return out
    }

    /// Number of non-overlapping matches in the document, or nil if `isCancelled` returned true.
    public func count(in tree: PieceTree, isCancelled: () -> Bool = { false }) -> Int? {
        var n = 0
        var cancelled = false
        scan(tree, 0..<tree.byteCount, onWindow: {
            if isCancelled() { cancelled = true }
            return !cancelled
        }) { _ in
            n += 1
            return true
        }
        return cancelled ? nil : n
    }

    // MARK: Scanning

    /// Start of the first match lying entirely inside `range`.
    func first(in tree: PieceTree, _ range: Range<Int>) -> Int? {
        var hit: Int?
        scan(tree, range) { hit = $0; return false }
        return hit
    }

    /// Start of the last match lying entirely inside `range`, scanning windows from the end.
    func last(in tree: PieceTree, _ range: Range<Int>) -> Int? {
        let n = needle.count
        guard range.count >= n else { return nil }
        var buffer = [UInt8](repeating: 0, count: Self.bufferSize(for: range.count, needle: n))
        var windowEnd = range.upperBound - n + 1          // match starts are < windowEnd
        while windowEnd > range.lowerBound {
            let windowStart = max(range.lowerBound, windowEnd - Self.windowSize)
            let bytesEnd = min(range.upperBound, windowEnd + n - 1)
            let len = fill(&buffer, tree, windowStart..<bytesEnd)
            var found: Int?
            buffer.withUnsafeBytes { p in
                forEachMatch(p.baseAddress!, len) { at in
                    if windowStart + at < windowEnd { found = windowStart + at }
                    return true
                }
            }
            if let found { return found }
            windowEnd = windowStart
        }
        return nil
    }

    /// Calls `body` with each non-overlapping match start inside `range`, in order, until it returns false.
    func scan(_ tree: PieceTree, _ range: Range<Int>, onWindow: () -> Bool = { true }, _ body: (Int) -> Bool) {
        let n = needle.count
        guard n > 0, range.count >= n else { return }
        var buffer = [UInt8](repeating: 0, count: Self.bufferSize(for: range.count, needle: n))
        var windowStart = range.lowerBound
        var nextAllowed = range.lowerBound
        while windowStart <= range.upperBound - n {
            guard onWindow() else { return }
            let windowEnd = min(range.upperBound - n + 1, windowStart + Self.windowSize)   // exclusive, for starts
            let from = max(windowStart, nextAllowed)
            if from < windowEnd {
                let bytesEnd = min(range.upperBound, windowEnd + n - 1)
                let len = fill(&buffer, tree, from..<bytesEnd)
                var stop = false
                buffer.withUnsafeBytes { p in
                    forEachMatch(p.baseAddress!, len) { at in
                        let s = from + at
                        guard s < windowEnd else { return false }
                        nextAllowed = s + n
                        if !body(s) { stop = true; return false }
                        return true
                    }
                }
                if stop { return }
            }
            windowStart = windowEnd
        }
    }

    /// Window buffer size: no larger than the range, so small scans (visible-line highlights) stay cheap.
    static func bufferSize(for rangeCount: Int, needle n: Int) -> Int { min(rangeCount, windowSize + n) }

    /// Copies `range` of `tree` into `buffer` (folded when case-insensitive); returns the byte count.
    private func fill(_ buffer: inout [UInt8], _ tree: PieceTree, _ range: Range<Int>) -> Int {
        var len = 0
        let fold = !caseSensitive
        buffer.withUnsafeMutableBytes { dst in
            tree.forEachChunk(in: range) { chunk in
                if fold {
                    for (k, b) in chunk.enumerated() { dst[len + k] = Self.fold(b) }
                } else {
                    dst.baseAddress!.advanced(by: len).copyMemory(from: chunk.baseAddress!, byteCount: chunk.count)
                }
                len += chunk.count
                return true
            }
        }
        return len
    }

    /// Non-overlapping hits in `[0, len)`: `memchr` for the first byte (vectorized), then `memcmp`. About 10x
    /// faster than macOS `memmem` on a 1 GB log with 1.3M matches (45 vs 565 ms, see docs/phases/phase-3.md).
    private func forEachMatch(_ p: UnsafeRawPointer, _ len: Int, _ body: (Int) -> Bool) {
        let n = needle.count
        needle.withUnsafeBytes { nd in
            let first = Int32(nd[0])
            var at = 0
            while at + n <= len {
                guard let hit = memchr(p + at, first, len - n + 1 - at) else { return }
                let pos = UnsafeRawPointer(hit) - p
                if memcmp(hit, nd.baseAddress!, n) == 0 {
                    if !body(pos) { return }
                    at = pos + n
                } else {
                    at = pos + 1
                }
            }
        }
    }
}
