import EditorCore

/// Syntax highlight kinds for lines on screen (PLAN 3.7: queries for the viewport only). The view asks for the span
/// of its visible lines once per frame (`prepare`), so a screen costs one query over just those bytes; lines outside
/// the prepared span are queried on their own. Both are kept while the highlighter's generation (text and tree) is
/// unchanged. Lines over the 10 KB limit get no highlighting.
@MainActor
final class HighlightReader {
    /// Largest span queried at once; past it (many long lines), lines are queried one at a time.
    static let maxSpan = 64 << 10
    /// Most lines kept from single-line queries (cleared when reached).
    static let maxLines = 512

    let highlighter: Highlighter
    let generation: Int
    private var block = 0..<0
    private var kinds: [HighlightKind] = []
    /// Lines queried on their own, by start (outside `block`, e.g. when the visible span is over `maxSpan`).
    private var lines: [Int: [HighlightKind]] = [:]

    init(_ highlighter: Highlighter) {
        self.highlighter = highlighter
        generation = highlighter.generation
    }

    /// The cached reader if it still matches `h`'s text and tree, else a new one.
    static func current(_ cached: HighlightReader?, for h: Highlighter) -> HighlightReader {
        if let cached, cached.highlighter === h, cached.generation == h.generation { return cached }
        return HighlightReader(h)
    }

    /// Queries `range` (the visible lines) in one go, unless it is already covered or too large.
    func prepare(_ range: Range<Int>) {
        guard highlighter.hasTree, !range.isEmpty, range.count <= Self.maxSpan else { return }
        if range.lowerBound >= block.lowerBound && range.upperBound <= block.upperBound { return }
        kinds = highlighter.kinds(in: range)
        block = range.lowerBound..<(range.lowerBound + kinds.count)
    }

    /// Kinds of the bytes `start..<end` of one line, or nil (no tree yet, line too long).
    func kinds(line start: Int, end: Int) -> ArraySlice<HighlightKind>? {
        guard end - start <= Highlighter.lineLimit, highlighter.hasTree else { return nil }
        if start >= block.lowerBound && end <= block.upperBound {
            return kinds[(start - block.lowerBound)..<(end - block.lowerBound)]
        }
        if let k = lines[start], k.count == end - start { return k[...] }
        let k = highlighter.kinds(in: start..<end)
        guard k.count == end - start else { return nil }
        if lines.count >= Self.maxLines { lines.removeAll(keepingCapacity: true) }
        lines[start] = k
        return k[...]
    }
}
