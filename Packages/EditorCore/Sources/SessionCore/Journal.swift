import Darwin
import EditorCore

/// Large-tier session storage of one buffer (PLAN 5 Two tiers): the original (an APFS clone, a transcoded copy,
/// or a small original written once), the append-only add buffer, and a piece list. All names are files in
/// `buffers/`. Restoring maps the original and the add buffer and rebuilds the tree from the piece list.
public struct JournalRecord: Codable, Equatable, Sendable {
    /// The original's file; nil when the original is empty (a large Untitled buffer, PLAN 5).
    public var original: String?
    public var originalLength: Int
    /// The add buffer's file and how many of its bytes are valid (later bytes are left from a crash; PLAN 5).
    public var add: String
    public var addLength: Int
    /// Piece list snapshot (`<tab>.<rev>.pieces`).
    public var pieces: String
    /// Text length, checked against the piece list on restore.
    public var length: Int

    public init(original: String?, originalLength: Int, add: String, addLength: Int, pieces: String, length: Int) {
        self.original = original
        self.originalLength = originalLength
        self.add = add
        self.addLength = addLength
        self.pieces = pieces
        self.length = length
    }

    public var files: [String] { [original, add, pieces].compactMap { $0 } }
}

/// Binary piece-list format: magic "CEPL", version, add length, span count, spans (source byte, offset, length as
/// little-endian 64-bit), FNV-1a of everything before it. A 1 GB file with a few edits is a few hundred bytes.
public enum PieceList {
    static let magic: [UInt8] = Array("CEPL".utf8)
    static let version: UInt8 = 1

    public static func encode(_ spans: [PieceSpan], addLength: Int) -> [UInt8] {
        var out = magic
        out.append(version)
        out.reserveCapacity(5 + 16 + spans.count * 17 + 8)
        append(UInt64(addLength), to: &out)
        append(UInt64(spans.count), to: &out)
        for s in spans {
            out.append(s.source.rawValue)
            append(UInt64(s.offset), to: &out)
            append(UInt64(s.length), to: &out)
        }
        append(FNV1a.hash(out), to: &out)
        return out
    }

    /// Nil if the bytes are not an intact piece list.
    public static func decode(_ bytes: [UInt8]) -> (spans: [PieceSpan], addLength: Int)? {
        guard bytes.count >= 5 + 16 + 8, Array(bytes[0..<4]) == magic, bytes[4] == version else { return nil }
        let body = bytes.count - 8
        guard read(bytes, body) == FNV1a.hash(bytes[0..<body]) else { return nil }
        let addLength = Int(read(bytes, 5)), n = Int(read(bytes, 13))
        guard n >= 0, 21 + n * 17 == body else { return nil }
        var spans: [PieceSpan] = []
        spans.reserveCapacity(n)
        for i in 0..<n {
            let o = 21 + i * 17
            guard let source = Piece.Source(rawValue: bytes[o]) else { return nil }
            spans.append(PieceSpan(source: source, offset: Int(read(bytes, o + 1)), length: Int(read(bytes, o + 9))))
        }
        return (spans, addLength)
    }

    private static func append(_ v: UInt64, to out: inout [UInt8]) {
        for k in 0..<8 { out.append(UInt8(truncatingIfNeeded: v >> (8 * k))) }
    }

    private static func read(_ b: [UInt8], _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(b[o + k]) << (8 * k) }
        return v
    }
}
