/// Small fuzzy matcher for the command palette (PLAN 3.10): the query's characters must appear in order in the
/// candidate, case-insensitively. Matches at word starts, at the beginning and in runs score higher; gaps and
/// longer candidates score lower.
public enum FuzzyMatch {
    public struct Result: Equatable, Sendable {
        public let score: Int
        /// Matched characters as offsets into the candidate's `unicodeScalars`.
        public let positions: [Int]
    }

    static let startBonus = 12
    static let wordStartBonus = 8
    static let consecutiveBonus = 6
    static let caseBonus = 1
    static let gapPenalty = 2
    static let leadingPenalty = 1

    public static func match(_ query: String, _ candidate: String) -> Result? {
        let q = Array(query.unicodeScalars).filter { $0 != " " }
        let c = Array(candidate.unicodeScalars)
        guard !q.isEmpty else { return Result(score: 0, positions: []) }
        guard q.count <= c.count else { return nil }
        let ql = q.map(lower), cl = c.map(lower)
        let n = q.count, m = c.count
        // Score of matching any query character at j: base, word start, case.
        var bonus = [Int](repeating: 1, count: m)
        for j in 0..<m {
            if j == 0 { bonus[j] += startBonus }
            else if isSeparator(c[j - 1]) || (isLower(c[j - 1]) && isUpper(c[j])) || (!isDigit(c[j - 1]) && isDigit(c[j])) {
                bonus[j] += wordStartBonus
            }
        }
        let none = Int.min / 4
        // score[i][j]: best with q[i] matched at c[j]; from[i][j]: where q[i-1] was matched.
        var score = [[Int]](repeating: [Int](repeating: none, count: m), count: n)
        var from = [[Int]](repeating: [Int](repeating: -1, count: m), count: n)
        for i in 0..<n {
            var bestBefore = none, bestAt = -1         // max over k < j - 1 of score[i-1][k], for gaps
            for j in i..<m {
                if i > 0, j >= 2, score[i - 1][j - 2] > bestBefore { bestBefore = score[i - 1][j - 2]; bestAt = j - 2 }
                guard cl[j] == ql[i] else { continue }
                let own = bonus[j] + (c[j] == q[i] ? caseBonus : 0)
                if i == 0 {
                    score[0][j] = own - leadingPenalty * min(j, 8)
                    continue
                }
                let consecutive = j >= 1 && score[i - 1][j - 1] > none ? score[i - 1][j - 1] + consecutiveBonus : none
                let gapped = bestBefore > none ? bestBefore - gapPenalty : none
                if consecutive >= gapped, consecutive > none {
                    score[i][j] = own + consecutive; from[i][j] = j - 1
                } else if gapped > none {
                    score[i][j] = own + gapped; from[i][j] = bestAt
                }
            }
        }
        var best = none, end = -1
        for j in 0..<m where score[n - 1][j] > best { best = score[n - 1][j]; end = j }
        guard end >= 0 else { return nil }
        var positions = [Int](repeating: 0, count: n)
        var j = end
        for i in stride(from: n - 1, through: 0, by: -1) {
            positions[i] = j
            j = from[i][j]
        }
        return Result(score: best - (m - n) / 4, positions: positions)
    }

    /// Candidates that match, best first (stable for equal scores).
    public static func rank<T>(_ query: String, _ items: [T], key: (T) -> String) -> [(item: T, result: Result)] {
        var out: [(Int, T, Result)] = []
        for (i, item) in items.enumerated() {
            if let r = match(query, key(item)) { out.append((i, item, r)) }
        }
        out.sort { $0.2.score != $1.2.score ? $0.2.score > $1.2.score : $0.0 < $1.0 }
        return out.map { ($0.1, $0.2) }
    }

    private static func lower(_ s: Unicode.Scalar) -> Unicode.Scalar {
        if s.value >= 65 && s.value <= 90 { return Unicode.Scalar(s.value + 32)! }
        if s.value < 128 { return s }
        return s.properties.lowercaseMapping.unicodeScalars.first ?? s
    }
    private static func isUpper(_ s: Unicode.Scalar) -> Bool { s.properties.isUppercase }
    private static func isLower(_ s: Unicode.Scalar) -> Bool { s.properties.isLowercase }
    private static func isDigit(_ s: Unicode.Scalar) -> Bool { s.value >= 48 && s.value <= 57 }
    private static func isSeparator(_ s: Unicode.Scalar) -> Bool {
        " -_/.:\\()[]".unicodeScalars.contains(s)
    }
}

/// A Markdown ATX heading (`#` palette mode, PLAN 3.10).
public struct MarkdownHeading: Equatable, Sendable {
    public let level: Int
    public let title: String
    /// Byte offset of the heading line.
    public let offset: Int
}

extension PieceTree {
    /// ATX headings (`#` to `######` then a space) outside fenced code blocks, scanning at most `limit` bytes.
    public func markdownHeadings(limit: Int = 20 << 20) -> [MarkdownHeading] {
        var out: [MarkdownHeading] = []
        var line: [UInt8] = []
        var lineStart = 0
        var pos = 0
        var inFence = false
        func finishLine() {
            var s = line[...]
            if s.last == 13 { s = s.dropLast() }
            let trimmed = s.drop { $0 == 32 }
            if trimmed.starts(with: [96, 96, 96]) || trimmed.starts(with: [126, 126, 126]) { inFence.toggle() }
            else if !inFence, s.first == 35 {
                let hashes = s.prefix { $0 == 35 }.count
                if hashes <= 6, s.count == hashes || s[s.startIndex + hashes] == 32 {
                    var title = s.dropFirst(hashes).drop { $0 == 32 }
                    while title.last == 32 || title.last == 35 { title = title.dropLast() }
                    out.append(MarkdownHeading(level: hashes, title: String(decoding: title, as: UTF8.self), offset: lineStart))
                }
            }
            line.removeAll(keepingCapacity: true)
        }
        forEachChunk(in: 0..<min(byteCount, limit)) { chunk in
            for b in chunk {
                if b == 10 { finishLine(); lineStart = pos + 1 } else if line.count < 512 { line.append(b) }
                pos += 1
            }
            return true
        }
        finishLine()
        return out
    }
}
