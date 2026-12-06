import Darwin

/// Counts `\n` bytes (PLAN 3.12: SIMD newline counting). Four independent 16-byte accumulators per
/// 64-byte block; compare masks are -1 per hit, so subtracting them counts. ~60 GB/s on M3 from cache.
public func countNewlines(_ p: UnsafeRawPointer, _ n: Int) -> Int {
    let nl = SIMD16<UInt8>(repeating: 10)
    @inline(__always) func hits(_ off: Int) -> SIMD16<Int8> {
        unsafeBitCast(p.loadUnaligned(fromByteOffset: off, as: SIMD16<UInt8>.self) .== nl, to: SIMD16<Int8>.self)
    }
    @inline(__always) func sum(_ x: SIMD16<Int8>) -> Int {
        Int(SIMD16<UInt16>(truncatingIfNeeded: SIMD16<UInt8>(truncatingIfNeeded: x)).wrappedSum())
    }
    var total = 0
    var i = 0
    while i + 64 <= n {
        // A byte lane holds at most 255 hits before it must be flushed.
        let blocks = min((n - i) / 64, 255)
        var a = SIMD16<Int8>(), b = a, c = a, d = a
        for _ in 0..<blocks {
            a &-= hits(i); b &-= hits(i + 16); c &-= hits(i + 32); d &-= hits(i + 48)
            i += 64
        }
        total += sum(a) + sum(b) + sum(c) + sum(d)
    }
    while i < n {
        if p.load(fromByteOffset: i, as: UInt8.self) == 10 { total += 1 }
        i += 1
    }
    return total
}

public func countNewlines(_ buffer: UnsafeRawBufferPointer) -> Int {
    guard let base = buffer.baseAddress else { return 0 }
    return countNewlines(base, buffer.count)
}

/// Offset of the `k`-th (0-based) newline in `[0, n)`, or nil.
func indexOfNewline(_ p: UnsafeRawPointer, _ n: Int, ordinal k: Int) -> Int? {
    var remaining = k
    var start = 0
    while start < n {
        guard let hit = memchr(p + start, 10, n - start) else { return nil }
        let at = UnsafeRawPointer(hit) - p
        if remaining == 0 { return at }
        remaining -= 1
        start = at + 1
    }
    return nil
}

/// Offset of the last newline in `[0, n)`, or nil.
func lastNewline(_ p: UnsafeRawPointer, _ n: Int) -> Int? {
    let nl = SIMD16<UInt8>(repeating: 10)
    var end = n
    while end >= 16 {
        let v = p.loadUnaligned(fromByteOffset: end - 16, as: SIMD16<UInt8>.self)
        if any(v .== nl) {
            for j in stride(from: end - 1, through: end - 16, by: -1) where p.load(fromByteOffset: j, as: UInt8.self) == 10 {
                return j
            }
        }
        end -= 16
    }
    for j in stride(from: end - 1, through: 0, by: -1) where p.load(fromByteOffset: j, as: UInt8.self) == 10 {
        return j
    }
    return nil
}

public enum UTF8Util {
    @inline(__always) public static func isContinuation(_ b: UInt8) -> Bool { b & 0xC0 == 0x80 }

    /// Moves `offset` back to the start of the code point containing it (at most 3 bytes) within `[lower, …)`.
    public static func codePointStart(at offset: Int, lower: Int, byteAt: (Int) -> UInt8) -> Int {
        var o = offset
        while o > lower, offset - o < 3, isContinuation(byteAt(o)) { o -= 1 }
        return o
    }
}

/// A growable byte buffer for the large per-chunk buffers of parallel search and Replace All (PLAN 3.12). From
/// 256 KB up it lives in its own VM pages: megabyte buffers from malloc, filled on worker threads, stay dirty in
/// malloc's regions after they are freed, and `malloc_zone_pressure_relief` does not return them. A parallel Replace
/// All in the 1 GB log kept about 30 MB that way. `munmap` returns the pages at once.
final class PageBuffer: @unchecked Sendable {
    private static let mapThreshold = 256 << 10
    private(set) var base: UnsafeMutableRawPointer
    private(set) var capacity: Int
    private(set) var count = 0

    init(capacity: Int) {
        (base, self.capacity) = Self.allocate(max(1, capacity))
    }

    deinit { Self.release(base, capacity) }

    var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: base, count: count) }

    func append(_ b: UnsafeRawBufferPointer) {
        guard let src = b.baseAddress, b.count > 0 else { return }
        if count + b.count > capacity {
            let (p, grown) = Self.allocate(max(2 * capacity, count + b.count))
            p.copyMemory(from: base, byteCount: count)
            Self.release(base, capacity)
            base = p
            capacity = grown
        }
        (base + count).copyMemory(from: src, byteCount: b.count)
        count += b.count
    }

    private static func allocate(_ n: Int) -> (UnsafeMutableRawPointer, Int) {
        guard n >= mapThreshold else { return (UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 16), n) }
        let page = Int(getpagesize())
        let size = (n + page - 1) / page * page
        guard let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), p != MAP_FAILED else {
            fatalError("out of memory")
        }
        return (p, size)
    }

    private static func release(_ p: UnsafeMutableRawPointer, _ capacity: Int) {
        if capacity >= mapThreshold { munmap(p, capacity) } else { p.deallocate() }
    }
}
