import Darwin

/// A run of bytes from the original file or the add buffer (PLAN 3.2). Stored compactly: pieces are capped
/// at `PieceTree.maxPieceLength`, so length and newline count fit in 32 bits.
public struct Piece: Sendable, Equatable {
    public enum Source: UInt8, Sendable { case original, add }

    public var offset: Int
    var length32: UInt32
    var newlines32: UInt32
    public var source: Source

    public init(source: Source, offset: Int, length: Int, newlines: Int) {
        self.source = source
        self.offset = offset
        self.length32 = UInt32(length)
        self.newlines32 = UInt32(newlines)
    }

    public var length: Int { Int(length32) }
    public var newlines: Int { Int(newlines32) }
}

/// Immutable B-tree node. Leaves hold pieces, internal nodes hold children; both cache byte and newline totals.
final class Node: Sendable {
    let byteCount: Int
    let newlineCount: Int
    let pieces: [Piece]
    let children: [Node]

    var isLeaf: Bool { children.isEmpty }

    init(pieces: [Piece]) {
        var b = 0, n = 0
        for p in pieces { b += p.length; n += p.newlines }
        byteCount = b
        newlineCount = n
        self.pieces = pieces
        children = []
    }

    init(children: [Node]) {
        var b = 0, n = 0
        for c in children { b += c.byteCount; n += c.newlineCount }
        byteCount = b
        newlineCount = n
        pieces = []
        self.children = children
    }
}

/// Result of a bounded newline search.
public enum NewlineSearch: Equatable, Sendable {
    case found(Int)
    /// Reached the document boundary without a newline.
    case boundary
    /// Gave up after the scan limit (only before the line index is ready).
    case unknown
}

/// Persistent piece tree (PLAN 3.2). A value is a snapshot: edits return a new tree sharing unchanged nodes,
/// so it can be handed to background work as is. All offsets are UTF-8 byte offsets.
public struct PieceTree: Sendable {
    public static let maxPieceLength = 1 << 16
    static let maxLeafPieces = 64
    static let maxChildren = 32
    /// How far a newline search scans bytes before it uses the tree's newline counts instead.
    static let directScanLimit = 1 << 16

    let root: Node
    public let original: ByteSource
    public let add: AddBuffer
    /// False until the line index has filled in newline counts for original pieces (PLAN 3.3).
    public let newlinesKnown: Bool

    init(root: Node, original: ByteSource, add: AddBuffer, newlinesKnown: Bool) {
        self.root = root
        self.original = original
        self.add = add
        self.newlinesKnown = newlinesKnown
    }

    /// A tree over `original` cut into `maxPieceLength` pieces. With `chunkNewlines` (one count per piece,
    /// from `LineIndex`) newline counts are known; without, they are filled in later by `withNewlineCounts`.
    public init(original: ByteSource, add: AddBuffer = AddBuffer(), chunkNewlines: [UInt32]? = nil) {
        let n = (original.count + Self.maxPieceLength - 1) / Self.maxPieceLength
        precondition(chunkNewlines == nil || chunkNewlines!.count == n)
        var pieces: [Piece] = []
        pieces.reserveCapacity(n)
        for i in 0..<n {
            let off = i * Self.maxPieceLength
            pieces.append(Piece(source: .original, offset: off, length: min(Self.maxPieceLength, original.count - off),
                                newlines: Int(chunkNewlines?[i] ?? 0)))
        }
        self.init(root: Self.build(pieces), original: original, add: add, newlinesKnown: chunkNewlines != nil)
    }

    /// A tree over `original` with newline counts computed now, on the calling thread (small sources).
    public init(indexing original: ByteSource, add: AddBuffer = AddBuffer()) {
        self.init(original: original, add: add, chunkNewlines: LineIndex.chunkCounts(original, range: 0..<LineIndex.chunkCount(original)))
    }

    /// A small in-memory document; newline counts are computed immediately.
    public init(_ bytes: some Collection<UInt8>) { self.init(indexing: ByteSource(bytes: bytes)) }

    public var byteCount: Int { root.byteCount }
    /// Valid only when `newlinesKnown`.
    public var newlineCount: Int { root.newlineCount }
    public var pieceCount: Int { Self.countPieces(root) }

    /// True if both values are the same snapshot.
    public func isIdentical(to other: PieceTree) -> Bool { root === other.root }

    // MARK: Reading

    @inline(__always)
    func pointer(_ p: Piece) -> UnsafeRawPointer {
        p.source == .original ? original.base! + p.offset : add.pointer(at: p.offset)
    }

    /// Calls `body` with contiguous byte runs covering `range`, in order, until it returns false.
    public func forEachChunk(in range: Range<Int>, _ body: (UnsafeRawBufferPointer) -> Bool) {
        let r = range.clamped(to: 0..<byteCount)
        guard !r.isEmpty else { return }
        _ = visit(root, base: 0, r, body)
    }

    private func visit(_ node: Node, base: Int, _ r: Range<Int>, _ body: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        var start = base
        if node.isLeaf {
            for p in node.pieces {
                let end = start + p.length
                if end > r.lowerBound {
                    if start >= r.upperBound { return false }
                    let lo = max(start, r.lowerBound) - start, hi = min(end, r.upperBound) - start
                    if !body(UnsafeRawBufferPointer(start: pointer(p) + lo, count: hi - lo)) { return false }
                }
                start = end
            }
            return true
        }
        for c in node.children {
            let end = start + c.byteCount
            if end > r.lowerBound {
                if start >= r.upperBound { return false }
                if !visit(c, base: start, r, body) { return false }
            }
            start = end
        }
        return true
    }

    /// Like `forEachChunk`, from the end of `range` backwards.
    public func forEachChunkReversed(in range: Range<Int>, _ body: (UnsafeRawBufferPointer) -> Bool) {
        let r = range.clamped(to: 0..<byteCount)
        guard !r.isEmpty else { return }
        _ = visitReversed(root, end: root.byteCount, r, body)
    }

    private func visitReversed(_ node: Node, end: Int, _ r: Range<Int>, _ body: (UnsafeRawBufferPointer) -> Bool) -> Bool {
        var e = end
        if node.isLeaf {
            for p in node.pieces.reversed() {
                let start = e - p.length
                if start < r.upperBound {
                    if e <= r.lowerBound { return false }
                    let lo = max(start, r.lowerBound) - start, hi = min(e, r.upperBound) - start
                    if !body(UnsafeRawBufferPointer(start: pointer(p) + lo, count: hi - lo)) { return false }
                }
                e = start
            }
            return true
        }
        for c in node.children.reversed() {
            let start = e - c.byteCount
            if start < r.upperBound {
                if e <= r.lowerBound { return false }
                if !visitReversed(c, end: e, r, body) { return false }
            }
            e = start
        }
        return true
    }

    public func copyBytes(_ range: Range<Int>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(range.clamped(to: 0..<byteCount).count)
        forEachChunk(in: range) { out.append(contentsOf: $0); return true }
        return out
    }

    public func byte(at offset: Int) -> UInt8 {
        var b: UInt8 = 0
        forEachChunk(in: offset..<(offset + 1)) { b = $0[0]; return false }
        return b
    }

    // MARK: Lines (PLAN 3.3)

    /// Number of newlines in `[0, offset)`. Requires `newlinesKnown`.
    public func newlines(before offset: Int) -> Int {
        precondition(newlinesKnown)
        var node = root
        var start = 0, count = 0
        let target = min(max(offset, 0), byteCount)
        while !node.isLeaf {
            var chosen: Node?
            for c in node.children {
                if target < start + c.byteCount { chosen = c; break }
                start += c.byteCount; count += c.newlineCount
            }
            guard let chosen else { return count }   // target is the end of the document
            node = chosen
        }
        for p in node.pieces {
            if target < start + p.length {
                return count + countNewlines(pointer(p), target - start)
            }
            start += p.length; count += p.newlines
        }
        return count
    }

    /// Byte offset where 0-based `line` starts. Requires `newlinesKnown`; `line` is clamped to the last line.
    public func lineStart(_ line: Int) -> Int {
        precondition(newlinesKnown)
        guard line > 0 else { return 0 }
        guard line <= root.newlineCount else { return lineStart(root.newlineCount) }
        var k = line - 1                     // ordinal of the newline that ends the previous line
        var node = root
        var start = 0
        while !node.isLeaf {
            for c in node.children {
                if k < c.newlineCount { node = c; break }
                k -= c.newlineCount; start += c.byteCount
            }
        }
        for p in node.pieces {
            if k < p.newlines { return start + indexOfNewline(pointer(p), p.length, ordinal: k)! + 1 }
            k -= p.newlines; start += p.length
        }
        preconditionFailure("newline counts inconsistent")
    }

    /// Offset of the first newline at or after `offset`.
    public func nextNewline(from offset: Int, scanLimit: Int = 4 << 20) -> NewlineSearch {
        var scanned = 0
        var result = NewlineSearch.boundary
        let limit = newlinesKnown ? Self.directScanLimit : scanLimit
        forEachChunk(in: offset..<byteCount) { chunk in
            if let hit = memchr(chunk.baseAddress!, 10, chunk.count) {
                result = .found(offset + scanned + (UnsafeRawPointer(hit) - chunk.baseAddress!))
                return false
            }
            scanned += chunk.count
            if scanned >= limit { result = .unknown; return false }
            return true
        }
        guard result == .unknown, newlinesKnown else { return result }
        let n = newlines(before: offset)
        return n == root.newlineCount ? .boundary : .found(lineStart(n + 1) - 1)
    }

    /// Start of the line containing `offset`, or nil if unknown within `scanLimit` (before the line index is ready).
    public func lineStart(containing offset: Int, scanLimit: Int = 4 << 20) -> Int? {
        let target = min(max(offset, 0), byteCount)
        var scanned = 0
        var result: Int?? = .none            // .some(nil) = gave up
        let limit = newlinesKnown ? Self.directScanLimit : scanLimit
        forEachChunkReversed(in: 0..<target) { chunk in
            if let i = lastNewline(chunk.baseAddress!, chunk.count) {
                result = .some(target - scanned - chunk.count + i + 1)
                return false
            }
            scanned += chunk.count
            if scanned >= limit { result = .some(nil); return false }
            return true
        }
        switch result {
        case .none: return 0
        case .some(.some(let s)): return s
        case .some(.none): return newlinesKnown ? lineStart(newlines(before: target)) : nil
        }
    }

    // MARK: Editing

    /// Inserts `bytes` at `offset`. Appends to the shared add buffer; older snapshots are unaffected.
    public func inserting(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> PieceTree {
        precondition(offset >= 0 && offset <= byteCount)
        guard bytes.count > 0 else { return self }
        return inserting(pieces: add.append(bytes), at: offset)
    }

    /// Inserts pieces already in the add buffer (shared by several insertions of the same bytes).
    func inserting(pieces new: [Piece], at offset: Int) -> PieceTree {
        guard !new.isEmpty else { return self }
        var nodes = insert(root, at: offset, new)
        while nodes.count > 1 { nodes = Self.group(nodes) }
        return PieceTree(root: nodes[0], original: original, add: add, newlinesKnown: newlinesKnown)
    }

    public func inserting(_ bytes: some Collection<UInt8>, at offset: Int) -> PieceTree {
        let a = Array(bytes)
        return a.withUnsafeBytes { inserting($0, at: offset) }
    }

    public func deleting(_ range: Range<Int>) -> PieceTree {
        precondition(range.lowerBound >= 0 && range.upperBound <= byteCount)
        guard !range.isEmpty else { return self }
        var node = delete(root, range) ?? Node(pieces: [])
        while !node.isLeaf && node.children.count == 1 { node = node.children[0] }
        return PieceTree(root: node, original: original, add: add, newlinesKnown: newlinesKnown)
    }

    public func replacing(_ range: Range<Int>, with bytes: some Collection<UInt8>) -> PieceTree {
        deleting(range).inserting(bytes, at: range.lowerBound)
    }

    /// Newline count of the bytes `[lo, hi)` of `p` when counts are trustworthy for this piece, else 0.
    private func newlines(of p: Piece, _ lo: Int, _ hi: Int) -> Int {
        guard newlinesKnown || p.source == .add else { return 0 }
        return countNewlines(pointer(p) + lo, hi - lo)
    }

    private func split(_ p: Piece, at k: Int) -> (Piece, Piece) {
        let leftNL = newlines(of: p, 0, k)
        let rightNL = (newlinesKnown || p.source == .add) ? p.newlines - leftNL : 0
        return (Piece(source: p.source, offset: p.offset, length: k, newlines: leftNL),
                Piece(source: p.source, offset: p.offset + k, length: p.length - k, newlines: rightNL))
    }

    private func insert(_ node: Node, at offset: Int, _ new: [Piece]) -> [Node] {
        if node.isLeaf {
            var ps = node.pieces
            var start = 0
            var i = 0
            while i < ps.count, start + ps[i].length <= offset { start += ps[i].length; i += 1 }
            if i < ps.count, offset > start {
                let (l, r) = split(ps[i], at: offset - start)
                ps[i] = l
                ps.insert(r, at: i + 1)
                i += 1
            }
            ps.insert(contentsOf: new, at: i)
            // Coalesce typing: an add piece directly followed by the add bytes appended right after it.
            if i > 0, let merged = Self.merge(ps[i - 1], ps[i]) {
                ps[i - 1] = merged
                ps.remove(at: i)
            }
            return Self.chunk(ps, Self.maxLeafPieces).map(Node.init(pieces:))
        }
        var start = 0
        var idx = node.children.count - 1
        for (i, c) in node.children.enumerated() {
            if offset <= start + c.byteCount { idx = i; break }
            start += c.byteCount
        }
        var kids = node.children
        kids.replaceSubrange(idx...idx, with: insert(kids[idx], at: offset - start, new))
        return Self.chunk(kids, Self.maxChildren).map(Node.init(children:))
    }

    private static func merge(_ a: Piece, _ b: Piece) -> Piece? {
        guard a.source == .add, b.source == .add, a.offset + a.length == b.offset,
              a.length + b.length <= maxPieceLength,
              a.offset >> AddBuffer.chunkShift == (b.offset + b.length - 1) >> AddBuffer.chunkShift
        else { return nil }
        return Piece(source: .add, offset: a.offset, length: a.length + b.length, newlines: a.newlines + b.newlines)
    }

    private func delete(_ node: Node, _ r: Range<Int>) -> Node? {
        var start = 0
        if node.isLeaf {
            var out: [Piece] = []
            out.reserveCapacity(node.pieces.count + 1)
            for p in node.pieces {
                let end = start + p.length
                defer { start = end }
                if end <= r.lowerBound || start >= r.upperBound { out.append(p); continue }
                if start < r.lowerBound {   // keep a head
                    let k = r.lowerBound - start
                    out.append(Piece(source: p.source, offset: p.offset, length: k, newlines: newlines(of: p, 0, k)))
                }
                if end > r.upperBound {     // keep a tail
                    let k = r.upperBound - start
                    out.append(Piece(source: p.source, offset: p.offset + k, length: p.length - k,
                                     newlines: newlines(of: p, k, p.length)))
                }
            }
            return out.isEmpty ? nil : Node(pieces: out)
        }
        var kids: [Node] = []
        kids.reserveCapacity(node.children.count)
        for c in node.children {
            let end = start + c.byteCount
            defer { start = end }
            if end <= r.lowerBound || start >= r.upperBound { kids.append(c); continue }
            if start >= r.lowerBound && end <= r.upperBound { continue }
            if let n = delete(c, (r.lowerBound - start)..<(r.upperBound - start)) { kids.append(n) }
        }
        return kids.isEmpty ? nil : Node(children: kids)
    }

    // MARK: Line index application

    /// A copy with newline counts of original pieces filled in from per-chunk counts (`LineIndex`).
    public func withNewlineCounts(_ chunkCounts: [UInt32]) -> PieceTree {
        if newlinesKnown { return self }
        return PieceTree(root: recount(root, chunkCounts), original: original, add: add, newlinesKnown: true)
    }

    private func recount(_ node: Node, _ table: [UInt32]) -> Node {
        if !node.isLeaf { return Node(children: node.children.map { recount($0, table) }) }
        return Node(pieces: node.pieces.map { p in
            guard p.source == .original else { return p }
            var q = p
            let chunk = p.offset / Self.maxPieceLength
            let aligned = p.offset % Self.maxPieceLength == 0
                && p.length == min(Self.maxPieceLength, original.count - p.offset)
            q.newlines32 = aligned ? table[chunk] : UInt32(countNewlines(pointer(p), p.length))
            return q
        })
    }

    // MARK: Building

    static func build(_ pieces: [Piece]) -> Node {
        var nodes = chunk(pieces, maxLeafPieces).map(Node.init(pieces:))
        if nodes.isEmpty { return Node(pieces: []) }
        while nodes.count > 1 { nodes = group(nodes) }
        return nodes[0]
    }

    private static func group(_ nodes: [Node]) -> [Node] {
        chunk(nodes, maxChildren).map(Node.init(children:))
    }

    /// Splits into balanced runs of at most `max` (one run if it already fits).
    private static func chunk<T>(_ a: [T], _ max: Int) -> [[T]] {
        if a.count <= max { return a.isEmpty ? [] : [a] }
        let parts = (a.count + max - 1) / max
        let size = (a.count + parts - 1) / parts
        return stride(from: 0, to: a.count, by: size).map { Array(a[$0..<Swift.min($0 + size, a.count)]) }
    }

    private static func countPieces(_ n: Node) -> Int {
        n.isLeaf ? n.pieces.count : n.children.reduce(0) { $0 + countPieces($1) }
    }

    /// Tree depth and invariant check, for tests.
    func checkInvariants() -> Int {
        func check(_ n: Node) -> Int {
            if n.isLeaf {
                precondition(n.pieces.allSatisfy { $0.length > 0 && $0.length <= Self.maxPieceLength })
                return 1
            }
            let depths = Set(n.children.map(check))
            precondition(depths.count == 1, "unbalanced")
            precondition(n.byteCount == n.children.reduce(0) { $0 + $1.byteCount })
            return depths.first! + 1
        }
        return check(root)
    }
}

/// A run of the document in source coordinates: the persistent form of a piece list (PLAN 5 large tier).
public struct PieceSpan: Equatable, Sendable {
    public var source: Piece.Source
    public var offset: Int
    public var length: Int

    public init(source: Piece.Source, offset: Int, length: Int) {
        self.source = source
        self.offset = offset
        self.length = length
    }
}

extension PieceTree {
    /// Calls `body` with every piece in document order.
    public func forEachPiece(_ body: (Piece) -> Void) {
        func walk(_ n: Node) {
            if n.isLeaf { n.pieces.forEach(body) } else { n.children.forEach(walk) }
        }
        walk(root)
    }

    /// The document as runs of its sources, adjacent pieces that continue each other merged. A 1 GB file with a
    /// few edits is a handful of spans, so the hot-exit piece list stays a few KB.
    public func spans() -> [PieceSpan] {
        var out: [PieceSpan] = []
        forEachPiece { p in
            if var last = out.last, last.source == p.source, last.offset + last.length == p.offset {
                last.length += p.length
                out[out.count - 1] = last
            } else {
                out.append(PieceSpan(source: p.source, offset: p.offset, length: p.length))
            }
        }
        return out
    }

    /// A tree from `spans` over `original` and `add` (restoring a hot-exit journal). Original runs are cut on the
    /// line index's 64 KB grid, so `withNewlineCounts` can use per-chunk counts; add runs never cross an add
    /// buffer chunk and their newlines are counted now. Original newline counts are computed now for in-memory
    /// sources and left to the background line index for mapped ones. Nil if a span lies outside its source.
    public init?(original: ByteSource, add: AddBuffer, spans: [PieceSpan]) {
        var pieces: [Piece] = []
        let addChunk = AddBuffer.chunkSize
        for s in spans {
            let limit = s.source == .original ? original.count : add.count
            guard s.length > 0, s.offset >= 0, s.offset + s.length <= limit else { return nil }
            var o = s.offset
            let end = s.offset + s.length
            while o < end {
                let boundary = s.source == .original
                    ? (o / Self.maxPieceLength + 1) * Self.maxPieceLength
                    : min(o + Self.maxPieceLength, (o / addChunk + 1) * addChunk)
                let n = min(end, boundary) - o
                let nl = s.source == .add ? countNewlines(add.pointer(at: o), n) : 0
                pieces.append(Piece(source: s.source, offset: o, length: n, newlines: nl))
                o += n
            }
        }
        let tree = PieceTree(root: Self.build(pieces), original: original, add: add, newlinesKnown: original.count == 0)
        if tree.newlinesKnown || original.isMapped {
            self = tree
        } else {
            self = tree.withNewlineCounts(LineIndex.chunkCounts(original, range: 0..<LineIndex.chunkCount(original)))
        }
    }
}

// MARK: Many edits at once (multiple cursors, replace all)

extension PieceTree {
    /// Above this many edits, `replacing(_:arena:slices:)` rebuilds the piece list in one pass instead of editing
    /// the tree once per range (each path copy costs a leaf and its ancestors).
    static let bulkEditThreshold = 16

    /// Replaces each of `ranges` (sorted, non-overlapping) with the bytes `arena[slices[i]]`, as one new snapshot.
    /// The arena is appended to the add buffer once, so replacements with the same text (typing at many cursors)
    /// share bytes: each cursor's run stays one piece because the next keystroke's bytes follow it in the buffer.
    public func replacing(_ ranges: [Range<Int>], arena: [UInt8], slices: [Range<Int>]) -> PieceTree {
        precondition(ranges.count == slices.count)
        guard !ranges.isEmpty else { return self }
        let base = add.count
        if !arena.isEmpty { _ = arena.withUnsafeBytes { add.append($0) } }
        func pieces(_ s: Range<Int>, into out: inout [Piece]) {
            var o = base + s.lowerBound
            let end = base + s.upperBound
            while o < end {
                let boundary = min(o + Self.maxPieceLength, (o >> AddBuffer.chunkShift + 1) << AddBuffer.chunkShift)
                let n = min(end, boundary) - o
                Self.appendMerging(&out, Piece(source: .add, offset: o, length: n, newlines: countNewlines(add.pointer(at: o), n)))
                o += n
            }
        }
        if ranges.count <= Self.bulkEditThreshold {
            var t = self
            for i in ranges.indices.reversed() {
                var new: [Piece] = []
                pieces(slices[i], into: &new)
                t = t.deleting(ranges[i]).inserting(pieces: new, at: ranges[i].lowerBound)
            }
            return t
        }
        var out: [Piece] = []
        out.reserveCapacity(pieceCount + 2 * ranges.count)
        var i = 0
        var skipEnd = 0               // document bytes before this are deleted by an edit
        var pos = 0
        forEachPiece { p in
            let s = pos, e = pos + p.length
            pos = e
            var c = max(s, skipEnd)
            while c < e {
                if i < ranges.count, ranges[i].lowerBound < e {
                    let r = ranges[i]
                    let lo = max(r.lowerBound, c)
                    if lo > c { Self.appendMerging(&out, sub(p, s, c, lo)) }
                    pieces(slices[i], into: &out)
                    skipEnd = r.upperBound
                    c = max(lo, r.upperBound)
                    i += 1
                } else {
                    Self.appendMerging(&out, c == s ? p : sub(p, s, c, e))
                    c = e
                }
            }
        }
        while i < ranges.count { pieces(slices[i], into: &out); i += 1 }    // insertions at the end
        return PieceTree(root: Self.build(out), original: original, add: add, newlinesKnown: newlinesKnown)
    }

    /// The document bytes `[lo, hi)` of piece `p`, which starts at document offset `s`.
    private func sub(_ p: Piece, _ s: Int, _ lo: Int, _ hi: Int) -> Piece {
        let a = lo - s, b = hi - s
        var nl = 0
        if newlinesKnown || p.source == .add {
            // Count the shorter side; the piece's total is known.
            if b - a == p.length { nl = p.newlines }
            else if b - a <= p.length / 2 { nl = countNewlines(pointer(p) + a, b - a) }
            else { nl = p.newlines - countNewlines(pointer(p), a) - countNewlines(pointer(p) + b, p.length - b) }
        }
        return Piece(source: p.source, offset: p.offset + a, length: b - a, newlines: nl)
    }

    private static func appendMerging(_ out: inout [Piece], _ p: Piece) {
        if let last = out.last, let m = merge(last, p) { out[out.count - 1] = m } else { out.append(p) }
    }
}
