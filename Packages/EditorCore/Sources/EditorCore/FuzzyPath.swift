import Darwin
import Dispatch
import Synchronization

/// Quick-open matching over a `PathList` (PLAN 3.11): bytes only, linear per candidate, so 100k paths rank in
/// milliseconds. The query's characters must appear in order (ASCII case-insensitive). A match inside the file
/// name beats one spread over directories; word starts, runs and the start of the name score higher, gaps and
/// long paths lower. The tightest window is found the way fzf's v1 does: forward to the first complete match,
/// then backward from its end.
public enum FuzzyPath {
    public struct Hit: Sendable, Equatable {
        public let index: Int
        public let score: Int
        /// Matched bytes as offsets into the path.
        public let positions: [Int]
    }

    static let nameBonus = 40
    static let nameStartBonus = 16
    static let wordStartBonus = 8
    static let consecutiveBonus = 6
    static let gapPenalty = 1

    /// Query bytes: spaces dropped, ASCII lowercased.
    static func prepare(_ query: String) -> [UInt8] {
        query.utf8.filter { $0 != 32 }.map(lower)
    }

    @inline(__always) static func lower(_ b: UInt8) -> UInt8 { b &- 65 < 26 ? b | 0x20 : b }

    /// The best `limit` matches, best first (ties: shorter path, then path order). Runs `workers` slices in
    /// parallel. An empty query lists the first `limit` paths.
    public static func search(_ query: String, in list: PathList, limit: Int = 50,
                              workers: Int = ProcessInfoLite.activeCores, isCancelled: () -> Bool = { false }) -> [Hit] {
        let q = prepare(query)
        if q.isEmpty { return (0..<min(limit, list.count)).map { Hit(index: $0, score: 0, positions: []) } }
        let n = list.count
        let slices = max(1, min(workers, n / 2048 + 1))
        let per = (n + slices - 1) / slices
        let results = UnsafeMutableBufferPointer<[(Int, Int, Int)]>.allocate(capacity: slices)
        results.initialize(repeating: [])
        defer { results.deinitialize(); results.deallocate() }
        let cancelled = Atomic<Bool>(false)
        let check = isCancelled
        let sendableResults = UncheckedBox(results)
        withoutActuallyEscaping(check) { check in
            let cb = UncheckedBox(check)
            DispatchQueue.concurrentPerform(iterations: slices) { s in
                var top = TopK(limit)
                let lo = s * per, hi = min(n, lo + per)
                q.withUnsafeBufferPointer { qb in
                    for i in lo..<hi {
                        if i & 4095 == 0, s == 0, cb.value() { cancelled.store(true, ordering: .relaxed) }
                        if i & 4095 == 0, cancelled.load(ordering: .relaxed) { return }
                        let ns = list.nameStart(i)
                        list.withPath(i) { p in
                            if let sc = score(qb, p, nameStart: ns, positions: nil) { top.add((sc, p.count, i)) }
                        }
                    }
                }
                sendableResults.value[s] = top.items
            }
        }
        if cancelled.load(ordering: .relaxed) { return [] }
        var all: [(Int, Int, Int)] = []
        for s in 0..<slices { all += results[s] }
        all.sort(by: TopK.better)
        return all.prefix(limit).map { sc, _, i in
            var pos: [Int] = []
            q.withUnsafeBufferPointer { qb in list.withPath(i) { p in _ = score(qb, p, nameStart: list.nameStart(i), positions: &pos) } }
            return Hit(index: i, score: sc, positions: pos)
        }
    }

    /// Score of `q` against path `p`, or nil if it does not match. Fills `positions` when given.
    static func score(_ q: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>, nameStart: Int,
                      positions: UnsafeMutablePointer<[Int]>?) -> Int? {
        // Whole path first: most candidates fail here.
        guard let end = forwardEnd(q, p, from: 0) else { return nil }
        let inName = nameStart < p.count ? forwardEnd(q, p, from: nameStart) : nil
        let from = inName != nil ? nameStart : 0
        let e = inName ?? end
        let start = backwardStart(q, p, end: e, lowerBound: from)
        var sc = 0
        var prev = -2
        var k = start
        var pos: [Int] = []
        if positions != nil { pos.reserveCapacity(q.count) }
        for qc in q {
            while lower(p[k]) != qc { k += 1 }
            sc += 1
            if k == nameStart { sc += nameStartBonus }
            else if k == 0 || isWordStart(p, k) { sc += wordStartBonus }
            if prev == k - 1 { sc += consecutiveBonus } else if prev >= 0 { sc -= min(8, (k - prev - 1) * gapPenalty) }
            if positions != nil { pos.append(k) }
            prev = k
            k += 1
        }
        if inName != nil { sc += nameBonus }
        sc -= p.count / 16
        positions?.pointee = pos
        return sc
    }

    /// Index after the first complete in-order match of `q` in `p[from...]`, or nil.
    @inline(__always)
    static func forwardEnd(_ q: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        var k = from
        let n = p.count
        for qc in q {
            while k < n && lower(p[k]) != qc { k += 1 }
            if k == n { return nil }
            k += 1
        }
        return k
    }

    /// Start of the shortest match ending at `end` (backward greedy).
    @inline(__always)
    static func backwardStart(_ q: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>, end: Int, lowerBound: Int) -> Int {
        var k = end - 1
        var j = q.count - 1
        while j >= 0 && k >= lowerBound {
            if lower(p[k]) == q[j] { j -= 1 }
            if j >= 0 { k -= 1 }
        }
        return max(lowerBound, k)
    }

    @inline(__always)
    static func isWordStart(_ p: UnsafeBufferPointer<UInt8>, _ k: Int) -> Bool {
        let a = p[k - 1], b = p[k]
        switch a {
        case UInt8(ascii: "/"), UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: " "): return true
        default: return a &- 97 < 26 && b &- 65 < 26          // camelCase
        }
    }

    /// The `limit` best (score, length, index) triples seen.
    struct TopK {
        let limit: Int
        var items: [(Int, Int, Int)] = []
        init(_ limit: Int) { self.limit = limit }

        static func better(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Bool {
            a.0 != b.0 ? a.0 > b.0 : a.1 != b.1 ? a.1 < b.1 : a.2 < b.2
        }

        mutating func add(_ x: (Int, Int, Int)) {
            if items.count == limit, let worst = items.last, !Self.better(x, worst) { return }
            let i = items.firstIndex { Self.better(x, $0) } ?? items.count
            items.insert(x, at: i)
            if items.count > limit { items.removeLast() }
        }
    }
}

/// Converts byte offsets in UTF-8 `bytes` to offsets in its unicode scalars (palette bolding).
public func scalarOffsets(_ byteOffsets: [Int], in bytes: some Collection<UInt8>) -> [Int] {
    var out: [Int] = []
    var scalar = -1
    var k = 0
    var want = byteOffsets.makeIterator()
    var next = want.next()
    for b in bytes {
        if !UTF8Util.isContinuation(b) { scalar += 1 }
        while let n = next, n <= k { if n == k { out.append(scalar) }; next = want.next() }
        k += 1
    }
    return out
}

struct UncheckedBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
