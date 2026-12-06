import Darwin

/// Relative file paths of an open folder, sorted bytewise, all in one byte arena (PLAN 3.12: no per-file
/// `String`/`URL` objects). An entry is 8 bytes plus its path bytes; 100k files of ~50-byte paths take ~6 MB.
///
/// Byte order keeps every directory's descendants contiguous (all paths starting with `dir/`), so removing a
/// directory is one range. A value is a snapshot (copy-on-write arrays): background work gets a copy while the
/// owner keeps updating its own.
public struct PathList: Sendable {
    struct Entry: Sendable {
        var offset: UInt32
        var length: UInt16
        /// Start of the last component within the path.
        var nameStart: UInt16
    }

    private(set) var arena: [UInt8] = []
    private(set) var entries: [Entry] = []
    /// Arena bytes no entry refers to any more (removed paths); compacted when they dominate.
    private(set) var garbage = 0

    public static let maxPathLength = Int(UInt16.max)

    public init() {}

    /// Paths in any order; sorted and de-duplicated here.
    public init(_ paths: [[UInt8]]) {
        var b = Builder()
        for p in paths { b.append(p) }
        self = b.finish()
    }

    /// Collects paths, then sorts once (a folder walk).
    public struct Builder: Sendable {
        var list = PathList()
        public init() {}
        public mutating func append(_ path: some Collection<UInt8>) {
            guard !path.isEmpty, path.count <= PathList.maxPathLength else { return }
            list.entries.append(list.store(path))
        }
        public var count: Int { list.entries.count }
        public mutating func finish() -> PathList {
            let arena = list.arena
            arena.withUnsafeBufferPointer { a in
                list.entries.sort { PathList.compare(a, $0, a, $1) < 0 }
            }
            // De-duplicate (an event can report a path the walk also found).
            var out: [Entry] = []
            out.reserveCapacity(list.entries.count)
            arena.withUnsafeBufferPointer { a in
                for e in list.entries where out.last.map({ PathList.compare(a, $0, a, e) != 0 }) ?? true { out.append(e) }
            }
            list.entries = out
            return list
        }
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    /// Bytes held (arena + entries), for measurements.
    public var memoryBytes: Int { arena.capacity + entries.capacity * MemoryLayout<Entry>.stride }

    /// The path bytes of entry `i`.
    public func withPath<R>(_ i: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        let e = entries[i]
        return try arena.withUnsafeBufferPointer { a in
            try body(UnsafeBufferPointer(rebasing: a[Int(e.offset)..<(Int(e.offset) + Int(e.length))]))
        }
    }

    public func path(_ i: Int) -> String { withPath(i) { String(decoding: $0, as: UTF8.self) } }
    public func bytes(_ i: Int) -> [UInt8] { withPath(i) { Array($0) } }
    /// Offset of the last path component of entry `i`.
    public func nameStart(_ i: Int) -> Int { Int(entries[i].nameStart) }

    public var paths: [String] { (0..<count).map(path) }

    // MARK: Lookup

    /// Index of `path`, or where it would be inserted.
    public func find(_ path: some Collection<UInt8>) -> (found: Bool, index: Int) {
        let key = Array(path)
        return arena.withUnsafeBufferPointer { a in
            key.withUnsafeBufferPointer { k in
                var lo = 0, hi = entries.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    let c = Self.compare(a, entries[mid], k)
                    if c == 0 { return (true, mid) }
                    if c < 0 { lo = mid + 1 } else { hi = mid }
                }
                return (false, lo)
            }
        }
    }

    public func contains(_ path: some Collection<UInt8>) -> Bool { find(path).found }

    /// Indices of every path under directory `dir` (relative; empty means the root).
    public func range(under dir: some Collection<UInt8>) -> Range<Int> {
        guard !dir.isEmpty else { return 0..<count }
        var prefix = Array(dir)
        prefix.append(UInt8(ascii: "/"))
        let lo = find(prefix).index
        var after = prefix
        after[after.count - 1] = UInt8(ascii: "/") + 1        // "dir0": the first key past every "dir/…"
        return lo..<max(lo, find(after).index)
    }

    // MARK: Updates

    /// Adds `path`; false if it was there already.
    @discardableResult
    public mutating func insert(_ path: some Collection<UInt8>) -> Bool {
        guard !path.isEmpty, path.count <= Self.maxPathLength else { return false }
        let (found, i) = find(path)
        if found { return false }
        entries.insert(store(path), at: i)
        return true
    }

    /// Removes `path`; false if it was not there.
    @discardableResult
    public mutating func remove(_ path: some Collection<UInt8>) -> Bool {
        let (found, i) = find(path)
        guard found else { return false }
        garbage += Int(entries[i].length)
        entries.remove(at: i)
        compactIfNeeded()
        return true
    }

    /// Removes every path under directory `dir`; returns how many.
    @discardableResult
    public mutating func removeAll(under dir: some Collection<UInt8>) -> Int {
        let r = range(under: dir)
        guard !r.isEmpty else { return 0 }
        for e in entries[r] { garbage += Int(e.length) }
        entries.removeSubrange(r)
        compactIfNeeded()
        return r.count
    }

    /// Replaces the paths under `dir` with `paths` (a rescan of one directory).
    public mutating func replaceAll(under dir: some Collection<UInt8>, with paths: PathList) {
        removeAll(under: dir)
        for i in 0..<paths.count { paths.withPath(i) { _ = insert($0) } }
    }

    private mutating func store(_ path: some Collection<UInt8>) -> Entry {
        let offset = arena.count
        precondition(offset + path.count <= Int(UInt32.max), "path arena full")
        arena.append(contentsOf: path)
        var nameStart = 0
        var k = 0
        for b in path {
            k += 1
            if b == UInt8(ascii: "/") { nameStart = k }
        }
        return Entry(offset: UInt32(offset), length: UInt16(path.count), nameStart: UInt16(nameStart))
    }

    private mutating func compactIfNeeded() {
        guard garbage > 1 << 16, garbage * 2 > arena.count else { return }
        var fresh: [UInt8] = []
        fresh.reserveCapacity(arena.count - garbage)
        arena.withUnsafeBufferPointer { a in
            for i in entries.indices {
                let e = entries[i]
                entries[i].offset = UInt32(fresh.count)
                fresh.append(contentsOf: a[Int(e.offset)..<(Int(e.offset) + Int(e.length))])
            }
        }
        arena = fresh
        garbage = 0
    }

    // MARK: Comparison

    static func compare(_ a: UnsafeBufferPointer<UInt8>, _ x: Entry, _ b: UnsafeBufferPointer<UInt8>, _ y: Entry) -> Int32 {
        compare(a.baseAddress! + Int(x.offset), Int(x.length), b.baseAddress! + Int(y.offset), Int(y.length))
    }

    static func compare(_ a: UnsafeBufferPointer<UInt8>, _ x: Entry, _ key: UnsafeBufferPointer<UInt8>) -> Int32 {
        compare(a.baseAddress! + Int(x.offset), Int(x.length), key.baseAddress, key.count)
    }

    @inline(__always)
    static func compare(_ p: UnsafePointer<UInt8>, _ n: Int, _ q: UnsafePointer<UInt8>?, _ m: Int) -> Int32 {
        let c = m == 0 ? 0 : memcmp(p, q!, min(n, m))
        if c != 0 { return c }
        return n < m ? -1 : n > m ? 1 : 0
    }
}
