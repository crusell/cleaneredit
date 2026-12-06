/// Line endings (PLAN 3.9): detected from the first 1 MB and preserved as they are, mixed included. New lines use
/// the majority style; conversion is an explicit command.
public enum LineEnding: String, Sendable, CaseIterable, Equatable {
    case lf, crlf, cr

    public var bytes: [UInt8] {
        switch self {
        case .lf: [10]
        case .crlf: [13, 10]
        case .cr: [13]
        }
    }

    public var displayName: String {
        switch self {
        case .lf: "LF"
        case .crlf: "CRLF"
        case .cr: "CR"
        }
    }
}

public struct LineEndingStats: Sendable, Equatable {
    public var lf = 0
    public var crlf = 0
    public var cr = 0

    public init(lf: Int = 0, crlf: Int = 0, cr: Int = 0) { self.lf = lf; self.crlf = crlf; self.cr = cr }

    /// The style for new lines: the most common one, LF when there are none (ties prefer LF, then CRLF).
    public var majority: LineEnding {
        if crlf > lf && crlf >= cr { return .crlf }
        if cr > lf && cr > crlf { return .cr }
        return .lf
    }

    public var isMixed: Bool { [lf, crlf, cr].filter { $0 > 0 }.count > 1 }

    /// Counts line endings in the first `limit` bytes of `tree`.
    public static func detect(in tree: PieceTree, limit: Int = EncodingDetector.sampleSize) -> LineEndingStats {
        var s = LineEndingStats()
        var previousCR = false
        let end = min(tree.byteCount, limit)
        tree.forEachChunk(in: 0..<end) { chunk in
            for b in chunk {
                if b == 10 {
                    if previousCR { s.crlf += 1 } else { s.lf += 1 }
                    previousCR = false
                } else {
                    if previousCR { s.cr += 1 }
                    previousCR = b == 13
                }
            }
            return true
        }
        // A trailing CR counts as CR unless it is the last sampled byte of a longer document (its LF may follow).
        if previousCR && (end == tree.byteCount || tree.byte(at: end) != 10) { s.cr += 1 }
        else if previousCR { s.crlf += 1 }
        return s
    }
}

extension Array where Element == UInt8 {
    /// Converts every line ending (LF, CRLF, CR) to `style`. Used for pasted text.
    public func normalizingLineEndings(to style: LineEnding) -> [UInt8] {
        guard contains(10) || contains(13) else { return self }
        var out: [UInt8] = []
        out.reserveCapacity(count + count / 16)
        var i = 0
        while i < count {
            let b = self[i]
            if b == 13 {
                out.append(contentsOf: style.bytes)
                i += (i + 1 < count && self[i + 1] == 10) ? 2 : 1
            } else if b == 10 {
                out.append(contentsOf: style.bytes)
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        return out
    }
}
