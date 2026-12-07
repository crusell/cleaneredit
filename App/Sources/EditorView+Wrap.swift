import AppKit
import EditorCore

/// Soft wrap (PLAN 3.4): a line wider than the text area is shown as several rows, broken after spaces where it
/// can be, else between characters. Rows are the unit of layout, scrolling and vertical movement; a row starts
/// either at a line start or at a wrap point inside its line. Lines over `wrapLineLimit` are not wrapped (they
/// scroll sideways in segments, as without wrap), so giant lines cost no more than before.
extension EditorView {
    static let wrapLineLimit = 64 << 10

    /// Width text wraps at: the text area less room for the caret.
    var wrapWidth: CGFloat { max(style.advance * 8, textWidth - style.advance) }

    /// Starts of the rows of the line `[lineStart, lineEnd)`; just `[lineStart]` when it fits, is over the limit
    /// or wrap is off. Cached per line for the current text and width.
    func wrapStarts(lineStart: Int, lineEnd: Int) -> [Int] {
        let len = lineEnd - lineStart
        let width = wrapWidth
        // Each code point is at most one byte's worth of advance... except wide glyphs, which take 3-4 bytes.
        guard wrapping, len <= Self.wrapLineLimit, CGFloat(len) * style.advance > width else { return [lineStart] }
        let sameText = wrapCacheTree.map { tree.isIdentical(to: $0) } ?? false
        if !sameText || wrapCacheWidth != width || wrapCache.count > 4096 {
            wrapCache.removeAll(keepingCapacity: true)
            wrapCacheTree = tree
            wrapCacheWidth = width
        }
        if let c = wrapCache[lineStart] { return c }
        let starts = computeWrap(lineStart: lineStart, lineEnd: lineEnd, width: width)
        wrapCache[lineStart] = starts
        return starts
    }

    private func computeWrap(lineStart: Int, lineEnd: Int, width: CGFloat) -> [Int] {
        var starts = [lineStart]
        var rowX: Float = 0
        var breakAt: (byte: Int, x: Float)?        // just after the last space in the current row
        var baseX: Float = 0
        var s = lineStart
        let w = Float(width)
        while s < lineEnd {
            let e = s + Self.segmentBytes >= lineEnd ? lineEnd
                : UTF8Util.codePointStart(at: s + Self.segmentBytes, lower: s) { self.tree.byte(at: $0) }
            let bytes = tree.copyBytes(s..<e)
            let shaped = shaper.shape(bytes)
            let glyphs = shaped.glyphs
            for (i, g) in glyphs.enumerated() {
                let x = baseX + g.x
                let end = baseX + (i + 1 < glyphs.count ? glyphs[i + 1].x : Float(shaped.width))
                let b = s + Int(g.byte)
                if end - rowX > w, b > starts[starts.count - 1] {
                    if let br = breakAt, br.byte > starts[starts.count - 1] {
                        starts.append(br.byte); rowX = br.x
                    } else {
                        starts.append(b); rowX = x
                    }
                    breakAt = nil
                }
                let c = bytes[Int(g.byte)]
                if c == 32 || c == 9 { breakAt = (b + 1, end) }
            }
            baseX += Float(shaped.width)
            s = e
        }
        return starts
    }

    /// Display end and next row start for the row starting at `rowStart` (a line start or a wrap point).
    func rowExtent(_ rowStart: Int) -> (end: Int, next: Int?) {
        guard wrapping else { return lineBounds(rowStart) }
        let ls = tree.lineStart(containing: rowStart) ?? rowStart
        let (end, next) = lineBounds(ls)
        let starts = wrapStarts(lineStart: ls, lineEnd: end)
        if let i = starts.lastIndex(where: { $0 <= rowStart }), i + 1 < starts.count { return (starts[i + 1], starts[i + 1]) }
        return (end, next)
    }

    /// Start of the row holding `offset` (at a wrap point, the row it begins).
    func rowStart(containing offset: Int) -> Int? {
        guard let ls = tree.lineStart(containing: offset) else { return nil }
        guard wrapping else { return ls }
        return wrapStarts(lineStart: ls, lineEnd: lineBounds(ls).end).last { $0 <= offset } ?? ls
    }

    /// Start of the row above the row starting at `rowStart`.
    func rowStart(before rowStart: Int) -> Int? {
        guard rowStart > 0 else { return nil }
        return self.rowStart(containing: rowStart - 1)
    }

    /// Whether `offset` starts a line (not a wrap point).
    func isLineStart(_ offset: Int) -> Bool { offset == 0 || tree.byte(at: offset - 1) == 10 }
}
