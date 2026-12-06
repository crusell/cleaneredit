/// Text encodings (PLAN 3.9). The buffer is always UTF-8; other encodings are transcoded on open and back on save.
/// Only encodings that round-trip every byte are supported: UTF-8 keeps invalid bytes as they are, UTF-16 keeps
/// unpaired surrogates (as WTF-8), and the single-byte encodings map every byte to one code point.
public enum TextEncoding: String, Sendable, CaseIterable, Equatable {
    case utf8
    case utf16LE
    case utf16BE
    case windows1252
    case isoLatin1

    public var displayName: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf16LE: "UTF-16 LE"
        case .utf16BE: "UTF-16 BE"
        case .windows1252: "Windows-1252"
        case .isoLatin1: "ISO Latin-1"
        }
    }

    public var bom: [UInt8] {
        switch self {
        case .utf8: [0xEF, 0xBB, 0xBF]
        case .utf16LE: [0xFF, 0xFE]
        case .utf16BE: [0xFE, 0xFF]
        case .windows1252, .isoLatin1: []
        }
    }

    var isUTF16: Bool { self == .utf16LE || self == .utf16BE }
}

/// An encoding plus whether the file starts with a byte order mark (kept on save).
public struct EncodingInfo: Sendable, Equatable {
    public var encoding: TextEncoding
    public var hasBOM: Bool

    public init(_ encoding: TextEncoding, bom: Bool = false) {
        self.encoding = encoding
        hasBOM = bom && !encoding.bom.isEmpty
    }

    public static let utf8 = EncodingInfo(.utf8)

    public var displayName: String { encoding.displayName + (hasBOM ? " with BOM" : "") }
}

public enum EncodingDetector {
    /// Bytes examined for detection (PLAN 3.9: the first 1 MB).
    public static let sampleSize = 1 << 20

    public struct Result: Sendable, Equatable {
        public var info: EncodingInfo
        /// NUL bytes in a non-UTF-16 sample: the file is likely binary and opens read-only (PLAN 3.9).
        public var hasNUL: Bool
    }

    /// Detects the encoding from `sample` (the start of a file of `totalCount` bytes): BOM, then UTF-16 by the
    /// pattern of zero bytes, then UTF-8 validation, then Windows-1252 as the last resort.
    public static func detect(_ sample: UnsafeRawBufferPointer, totalCount: Int) -> Result {
        let n = sample.count
        let even = totalCount % 2 == 0
        if n >= 3, sample[0] == 0xEF, sample[1] == 0xBB, sample[2] == 0xBF {
            return Result(info: EncodingInfo(.utf8, bom: true), hasNUL: false)
        }
        if n >= 2, even, sample[0] == 0xFF, sample[1] == 0xFE {
            return Result(info: EncodingInfo(.utf16LE, bom: true), hasNUL: false)
        }
        if n >= 2, even, sample[0] == 0xFE, sample[1] == 0xFF {
            return Result(info: EncodingInfo(.utf16BE, bom: true), hasNUL: false)
        }
        // UTF-16 without BOM: text that is mostly ASCII has a zero in every other byte.
        var zeroEven = 0, zeroOdd = 0
        for i in 0..<n where sample[i] == 0 { if i & 1 == 0 { zeroEven += 1 } else { zeroOdd += 1 } }
        let pairs = max(1, n / 2)
        if even, n >= 4 {
            if zeroOdd * 10 >= pairs * 4, zeroEven * 20 < pairs { return Result(info: EncodingInfo(.utf16LE), hasNUL: false) }
            if zeroEven * 10 >= pairs * 4, zeroOdd * 20 < pairs { return Result(info: EncodingInfo(.utf16BE), hasNUL: false) }
        }
        let hasNUL = zeroEven + zeroOdd > 0
        let (valid, invalid) = UTF8Validation.scan(sample, allowTruncatedEnd: n < totalCount)
        // UTF-8 with some stray bytes stays UTF-8 (the bytes are kept); text whose high bytes almost never form
        // UTF-8 sequences is a single-byte encoding. Binary (NUL bytes) opens as UTF-8, read-only.
        if invalid == 0 || valid * 4 >= invalid || hasNUL { return Result(info: .utf8, hasNUL: hasNUL) }
        return Result(info: EncodingInfo(.windows1252), hasNUL: hasNUL)
    }
}

enum UTF8Validation {
    /// Length of the sequence starting with lead byte `b` (0 for an invalid lead, 1 for ASCII).
    @inline(__always) static func sequenceLength(_ b: UInt8) -> Int {
        switch b {
        case 0..<0x80: 1
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 0
        }
    }

    /// Decodes the sequence of `len` bytes at `p`. Returns nil when it is malformed (bad continuation, overlong,
    /// out of range), or a surrogate unless `allowSurrogates` (WTF-8, used for UTF-16 round trips).
    @inline(__always) static func decode(_ byte: (Int) -> UInt8, _ len: Int, allowSurrogates: Bool) -> UInt32? {
        let b0 = byte(0)
        var v: UInt32
        let minValue: UInt32
        switch len {
        case 1: return UInt32(b0)
        case 2: v = UInt32(b0 & 0x1F); minValue = 0x80
        case 3: v = UInt32(b0 & 0x0F); minValue = 0x800
        default: v = UInt32(b0 & 0x07); minValue = 0x10000
        }
        for k in 1..<len {
            let c = byte(k)
            guard c & 0xC0 == 0x80 else { return nil }
            v = v << 6 | UInt32(c & 0x3F)
        }
        guard v >= minValue, v <= 0x10FFFF else { return nil }
        if (0xD800...0xDFFF).contains(v) && !allowSurrogates { return nil }
        return v
    }

    /// Counts valid multi-byte sequences and invalid bytes.
    static func scan(_ p: UnsafeRawBufferPointer, allowTruncatedEnd: Bool) -> (valid: Int, invalid: Int) {
        var valid = 0, invalid = 0
        var i = 0
        let n = p.count
        while i < n {
            let b = p[i]
            if b < 0x80 { i += 1; continue }
            let len = sequenceLength(b)
            if len == 0 { invalid += 1; i += 1; continue }
            if i + len > n {
                if !allowTruncatedEnd { invalid += n - i }
                break
            }
            if decode({ p[i + $0] }, len, allowSurrogates: false) != nil { valid += 1; i += len } else { invalid += 1; i += 1 }
        }
        return (valid, invalid)
    }
}

/// Windows-1252 bytes 0x80–0x9F. The five undefined bytes map to the C1 control with the same value (as WHATWG
/// does), so every byte round-trips.
let windows1252High: [UInt16] = [
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
]

@inline(__always) func appendUTF8(_ v: UInt32, to out: inout [UInt8]) {
    switch v {
    case 0..<0x80: out.append(UInt8(v))
    case 0x80..<0x800:
        out.append(UInt8(0xC0 | v >> 6)); out.append(UInt8(0x80 | v & 0x3F))
    case 0x800..<0x10000:   // includes surrogates: WTF-8 for unpaired UTF-16 units
        out.append(UInt8(0xE0 | v >> 12)); out.append(UInt8(0x80 | (v >> 6) & 0x3F)); out.append(UInt8(0x80 | v & 0x3F))
    default:
        out.append(UInt8(0xF0 | v >> 18)); out.append(UInt8(0x80 | (v >> 12) & 0x3F))
        out.append(UInt8(0x80 | (v >> 6) & 0x3F)); out.append(UInt8(0x80 | v & 0x3F))
    }
}

/// A file cannot be decoded in the requested encoding (UTF-16 with an odd byte count).
public struct DecodingError: Error, Equatable, Sendable {}

/// Streaming decoder from a non-UTF-8 encoding to UTF-8 (no BOM handling: the caller skips it).
public struct TextDecoder {
    public let encoding: TextEncoding
    private var oddByte: UInt8?
    private var highSurrogate: UInt16?

    public init(_ encoding: TextEncoding) {
        precondition(encoding != .utf8)
        self.encoding = encoding
    }

    public mutating func decode(_ input: UnsafeRawBufferPointer, into out: inout [UInt8]) {
        out.reserveCapacity(out.count + input.count * (encoding.isUTF16 ? 2 : 1))
        switch encoding {
        case .isoLatin1:
            for b in input { appendUTF8(UInt32(b), to: &out) }
        case .windows1252:
            for b in input {
                appendUTF8(b >= 0x80 && b < 0xA0 ? UInt32(windows1252High[Int(b) - 0x80]) : UInt32(b), to: &out)
            }
        case .utf16LE, .utf16BE:
            let le = encoding == .utf16LE
            var i = 0
            if let first = oddByte, input.count > 0 {
                unit(le ? UInt16(first) | UInt16(input[0]) << 8 : UInt16(first) << 8 | UInt16(input[0]), &out)
                oddByte = nil
                i = 1
            }
            while i + 1 < input.count {
                let a = UInt16(input[i]), b = UInt16(input[i + 1])
                unit(le ? a | b << 8 : a << 8 | b, &out)
                i += 2
            }
            if i < input.count { oddByte = input[i] }
        case .utf8:
            preconditionFailure()
        }
    }

    @inline(__always) private mutating func unit(_ u: UInt16, _ out: inout [UInt8]) {
        if let hi = highSurrogate {
            highSurrogate = nil
            if (0xDC00...0xDFFF).contains(u) {
                appendUTF8(0x10000 + (UInt32(hi - 0xD800) << 10) + UInt32(u - 0xDC00), to: &out)
                return
            }
            appendUTF8(UInt32(hi), to: &out)          // unpaired high surrogate, kept as WTF-8
        }
        if (0xD800...0xDBFF).contains(u) { highSurrogate = u; return }
        appendUTF8(UInt32(u), to: &out)
    }

    /// Flushes pending state. Throws if a UTF-16 input had an odd number of bytes.
    public mutating func finish(into out: inout [UInt8]) throws(DecodingError) {
        if let hi = highSurrogate { appendUTF8(UInt32(hi), to: &out); highSurrogate = nil }
        if oddByte != nil { throw DecodingError() }
    }
}

/// The document contains a character the target encoding cannot represent, at UTF-8 byte offset `byteOffset`.
public struct EncodingError: Error, Equatable, Sendable {
    public let byteOffset: Int
}

/// Streaming encoder from the UTF-8 buffer to a target encoding (no BOM: the caller writes it).
public struct TextEncoder {
    public let encoding: TextEncoding
    private var carry: [UInt8] = []
    /// Document offset of the next input byte (for error positions).
    private var position = 0

    public init(_ encoding: TextEncoding) {
        precondition(encoding != .utf8)
        self.encoding = encoding
    }

    public mutating func encode(_ input: UnsafeRawBufferPointer, into out: inout [UInt8]) throws(EncodingError) {
        out.reserveCapacity(out.count + input.count * (encoding.isUTF16 ? 2 : 1))
        var i = 0
        if !carry.isEmpty {
            let need = UTF8Validation.sequenceLength(carry[0])
            while carry.count < need, i < input.count {
                carry.append(input[i])
                i += 1
            }
            if carry.count < need { return }
            let seq = carry
            try emit({ seq[$0] }, need, &out)
            position += need
            carry.removeAll()
        }
        while i < input.count {
            let b = input[i]
            if b < 0x80 {
                if encoding.isUTF16 { appendUnit(UInt16(b), &out) } else { out.append(b) }
                i += 1
                position += 1
                continue
            }
            let len = UTF8Validation.sequenceLength(b)
            guard len > 0 else { throw EncodingError(byteOffset: position) }
            if i + len > input.count {
                carry = Array(input[i...])
                return
            }
            let base = i
            try emit({ input[base + $0] }, len, &out)
            i += len
            position += len
        }
    }

    public mutating func finish(into out: inout [UInt8]) throws(EncodingError) {
        if !carry.isEmpty { throw EncodingError(byteOffset: position) }
    }

    @inline(__always) private func appendUnit(_ u: UInt16, _ out: inout [UInt8]) {
        if encoding == .utf16LE { out.append(UInt8(u & 0xFF)); out.append(UInt8(u >> 8)) }
        else { out.append(UInt8(u >> 8)); out.append(UInt8(u & 0xFF)) }
    }

    @inline(__always) private func emit(_ byte: (Int) -> UInt8, _ len: Int, _ out: inout [UInt8]) throws(EncodingError) {
        guard let v = UTF8Validation.decode(byte, len, allowSurrogates: encoding.isUTF16) else {
            throw EncodingError(byteOffset: position)
        }
        switch encoding {
        case .utf16LE, .utf16BE:
            if v >= 0x10000 {
                let w = v - 0x10000
                appendUnit(UInt16(0xD800 + (w >> 10)), &out)
                appendUnit(UInt16(0xDC00 + (w & 0x3FF)), &out)
            } else {
                appendUnit(UInt16(v), &out)
            }
        case .isoLatin1:
            guard v <= 0xFF else { throw EncodingError(byteOffset: position) }
            out.append(UInt8(v))
        case .windows1252:
            if v < 0x80 || (v >= 0xA0 && v <= 0xFF) { out.append(UInt8(v)); return }
            guard let k = windows1252High.firstIndex(of: UInt16(truncatingIfNeeded: v)), v <= 0xFFFF else {
                throw EncodingError(byteOffset: position)
            }
            out.append(UInt8(0x80 + k))
        case .utf8:
            preconditionFailure()
        }
    }
}
