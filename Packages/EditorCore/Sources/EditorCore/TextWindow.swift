/// A UTF-16 view of a small byte range around a position (PLAN 3.5). `NSTextInputClient` and accessibility
/// speak document-wide UTF-16 ranges; the editor exposes this window as "the document" instead of keeping
/// a UTF-16 index over GB files. Invalid UTF-8 decodes to one U+FFFD per byte, so offsets map back exactly.
public struct TextWindow: Sendable, Equatable {
    /// Document byte range covered by the window.
    public let range: Range<Int>
    public let utf16: [UInt16]
    /// Byte offset (relative to `range.lowerBound`) of each UTF-16 unit, plus one entry for the end.
    let byteOfUnit: [Int32]

    public init(bytes: some Collection<UInt8>, at start: Int) {
        let b = Array(bytes)
        var units: [UInt16] = []
        var map: [Int32] = []
        units.reserveCapacity(b.count)
        map.reserveCapacity(b.count + 1)
        var i = 0
        while i < b.count {
            let (scalar, len) = Self.decode(b, i)
            for u in UTF16.encode(scalar)! { units.append(u); map.append(Int32(i)) }
            i += len
        }
        map.append(Int32(b.count))
        range = start..<(start + b.count)
        utf16 = units
        byteOfUnit = map
    }

    /// A window of about `radius` bytes on each side of `offset`, cut at code point boundaries.
    public init(tree: PieceTree, around offset: Int, radius: Int = 4096) {
        self.init(tree: tree, from: offset - radius, maxLength: 2 * radius)
    }

    /// A window starting at `lower` (kept fixed while an IME composes), at most `maxLength` bytes long.
    public init(tree: PieceTree, from lower: Int, maxLength: Int) {
        var lo = min(max(lower, 0), tree.byteCount)
        while lo > 0, UTF8Util.isContinuation(tree.byte(at: lo)) { lo -= 1 }
        var hi = min(tree.byteCount, lo + maxLength)
        while hi > lo, hi < tree.byteCount, UTF8Util.isContinuation(tree.byte(at: hi)) { hi -= 1 }
        self.init(bytes: tree.copyBytes(lo..<hi), at: lo)
    }

    public var string: String { String(decoding: utf16, as: UTF16.self) }
    public var length: Int { utf16.count }

    /// UTF-16 offset (window-relative) of document byte `b`, clamped to the window.
    public func utf16Offset(forByte b: Int) -> Int {
        let rel = Int32(min(max(b, range.lowerBound), range.upperBound) - range.lowerBound)
        var lo = 0, hi = byteOfUnit.count - 1
        while lo < hi {                       // first unit whose byte offset >= rel
            let mid = (lo + hi) / 2
            if byteOfUnit[mid] < rel { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Document byte offset of window-relative UTF-16 offset `u`, clamped.
    public func byteOffset(forUTF16 u: Int) -> Int {
        range.lowerBound + Int(byteOfUnit[min(max(u, 0), byteOfUnit.count - 1)])
    }

    // MARK: Lines (accessibility, PLAN 3.6)

    /// Window-relative UTF-16 offset where each line starts; a line ends after its "\n". Always starts with 0.
    public func lineStarts() -> [Int] {
        var starts = [0]
        for (i, u) in utf16.enumerated() where u == 10 { starts.append(i + 1) }
        return starts
    }

    /// Number of lines in the window (one more than its newlines).
    public var lineCount: Int { lineStarts().count }

    /// Line (0-based, window-relative) containing UTF-16 offset `u`, clamped to the window.
    public func line(forUTF16 u: Int) -> Int {
        let starts = lineStarts()
        let target = min(max(0, u), utf16.count)
        var lo = 0, hi = starts.count - 1
        while lo < hi {                       // last start <= target
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= target { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// UTF-16 range of `line` including its "\n"; nil if the window has no such line.
    public func utf16Range(forLine line: Int) -> Range<Int>? {
        let starts = lineStarts()
        guard line >= 0, line < starts.count else { return nil }
        return starts[line]..<(line + 1 < starts.count ? starts[line + 1] : utf16.count)
    }

    /// Grapheme cluster boundary before/after document byte `b`, as a document byte offset.
    public func previousGrapheme(beforeByte b: Int) -> Int {
        let u = utf16Offset(forByte: b)
        var last = 0
        for boundary in graphemeBoundaries() { if boundary >= u { break }; last = boundary }
        return byteOffset(forUTF16: last)
    }

    public func nextGrapheme(afterByte b: Int) -> Int {
        let u = utf16Offset(forByte: b)
        for boundary in graphemeBoundaries() where boundary > u { return byteOffset(forUTF16: boundary) }
        return range.upperBound
    }

    func graphemeBoundaries() -> [Int] {
        let s = string
        var out: [Int] = []
        var i = s.startIndex
        while i < s.endIndex { out.append(i.utf16Offset(in: s)); i = s.index(after: i) }
        out.append(utf16.count)
        return out
    }

    /// Decodes one scalar at `i`; invalid or truncated sequences give U+FFFD for one byte.
    static func decode(_ b: [UInt8], _ i: Int) -> (Unicode.Scalar, Int) {
        let replacement = (Unicode.Scalar(0xFFFD)!, 1)
        let b0 = b[i]
        if b0 < 0x80 { return (Unicode.Scalar(b0), 1) }
        let len: Int, minValue: UInt32
        var v: UInt32
        switch b0 {
        case 0xC2...0xDF: len = 2; v = UInt32(b0 & 0x1F); minValue = 0x80
        case 0xE0...0xEF: len = 3; v = UInt32(b0 & 0x0F); minValue = 0x800
        case 0xF0...0xF4: len = 4; v = UInt32(b0 & 0x07); minValue = 0x10000
        default: return replacement
        }
        guard i + len <= b.count else { return replacement }
        for k in 1..<len {
            let c = b[i + k]
            guard UTF8Util.isContinuation(c) else { return replacement }
            v = v << 6 | UInt32(c & 0x3F)
        }
        guard v >= minValue, let s = Unicode.Scalar(v) else { return replacement }
        return (s, len)
    }
}
