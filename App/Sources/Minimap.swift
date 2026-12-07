import AppKit
import EditorCore

/// Sublime-style overview strip (PLAN 3.4; a setting, default off). Drawn in the editor's Metal pass: each run of
/// non-whitespace on a line becomes one solid quad (one device pixel per column, two per line). It shows the lines
/// around the viewport that fit its height and scrolls proportionally, so for huge files the cost stays constant.
/// Lines come from the line index (`lineStart(_:)`) and are clipped to the strip's width without shaping. Each
/// line's runs and search-match marks are cached for the current text; scrolling computes only the lines that came
/// into view.
@MainActor
final class Minimap {
    static let width: CGFloat = 110
    /// Device pixels per line and per column.
    static let linePixels: CGFloat = 2
    static let columnPixels: CGFloat = 1
    static let tabColumns = 4

    struct Line {
        let start: Int
        let next: Int?
        /// Runs as column << 16 | length.
        let runs: [UInt32]
        /// Highlight kind of each run (empty without syntax highlighting).
        let runKinds: [HighlightKind]
        /// Columns of search matches on the line (start << 16 | length).
        var marks: [UInt32]
    }

    private var lines: [Line] = []
    private var cachedVersion = -1
    private weak var cachedBuffer: EditBuffer?
    /// First document line (0-based) of the strip in the last frame, and the viewport's top line.
    private(set) var firstLine = 0
    private(set) var topLine = 0
    private var markSearch: TextSearch?
    /// Syntax colors (PLAN 3.4: colored from highlighting when available); its own reader, as the strip covers
    /// more lines than the view.
    private var highlights: HighlightReader?

    func invalidate() { lines = []; cachedVersion = -1; highlights = nil }

    /// Lines that fit: strip height / line height.
    func capacity(_ view: EditorView) -> Int { max(1, Int(view.bounds.height * view.scale / Self.linePixels)) }

    /// Columns that fit in the strip.
    func columns(_ view: EditorView) -> Int { max(1, Int(Self.width * view.scale / Self.columnPixels)) - 4 }

    /// Places the strip for the current viewport: proportional scrolling between the first and last line.
    private func place(_ view: EditorView) -> (first: Int, firstStart: Int, top: Int) {
        let tree = view.tree
        let cap = capacity(view)
        let viewRows = max(1, Int(view.bounds.height / view.style.rowHeight))
        guard tree.newlinesKnown else {
            // Before the line index: the strip starts at the viewport.
            return (0, view.anchor, 0)
        }
        let total = tree.newlineCount + 1
        let top = tree.newlines(before: view.anchor)
        let first: Int
        if total <= cap { first = 0 } else {
            let frac = Double(top) / Double(max(1, total - viewRows))
            first = max(0, min(total - cap, top - Int(frac * Double(max(0, cap - viewRows)))))
        }
        return (first, tree.lineStart(first), top)
    }

    func appendQuads(_ view: EditorView, theme: EditorView.Theme, into quads: inout [Quad]) {
        let p = place(view)
        let buffer = view.buffer
        let h = view.document.highlighter
        h?.update(view.tree)
        let reader = h.map { HighlightReader.current(highlights, for: $0) }
        if reader !== highlights {
            highlights = reader
            lines = []
        }
        if cachedVersion != buffer.version || cachedBuffer !== buffer || markSearch !== view.findHighlight {
            lines = []
            cachedVersion = buffer.version
            cachedBuffer = buffer
            markSearch = view.findHighlight
        }
        firstLine = p.first
        topLine = p.top
        let cap = capacity(view)
        if lines.isEmpty, let highlights, view.tree.newlinesKnown {
            // Rebuilding the strip: one query for all of its lines.
            let tree = view.tree
            let end = p.first + cap <= tree.newlineCount ? tree.lineStart(p.first + cap) : tree.byteCount
            highlights.prepare(p.firstStart..<end)
        }
        updateLines(view, from: p.firstStart, count: cap)

        let sc = Float(view.scale)
        let r = view.minimapRect
        let x0 = Float(r.minX) * sc + 2
        let lh = Float(Self.linePixels), cw = Float(Self.columnPixels)
        // Viewport box.
        let rowsVisible = Float(view.bounds.height / view.style.rowHeight)
        let boxTop: Float
        if view.tree.newlinesKnown {
            boxTop = (Float(p.top - p.first) + Float(view.yOffset / view.style.rowHeight)) * lh
        } else {
            boxTop = 0
        }
        quads.append(.solid(Float(r.minX) * sc, boxTop, Float(r.width) * sc, rowsVisible * lh, theme.minimapBox))
        // Primary cursor line.
        let head = buffer.selection.head
        for (k, line) in lines.prefix(cap).enumerated() {
            let y = Float(k) * lh
            if head >= line.start && (line.next.map { head < $0 } ?? true) {
                quads.append(.solid(Float(r.minX) * sc, y, Float(r.width) * sc, lh, theme.selection))
            }
            for (i, run) in line.runs.enumerated() {
                let color = line.runKinds.isEmpty ? theme.minimapText : theme.minimapSyntax[Int(line.runKinds[i].rawValue)]
                quads.append(.solid(x0 + Float(run >> 16) * cw, y, Float(run & 0xFFFF) * cw, lh - 0.5, color))
            }
            for m in line.marks {
                quads.append(.solid(x0 + Float(m >> 16) * cw, y - 0.5, max(2, Float(m & 0xFFFF) * cw), lh + 1, theme.minimapMark))
            }
        }
    }

    /// Makes `lines` start at `start` with up to `count` entries, reusing cached lines.
    private func updateLines(_ view: EditorView, from start: Int, count: Int) {
        if let i = index(of: start) {
            if i > 0 { lines.removeFirst(i) }
        } else if let first = lines.first, start < first.start {
            // Scrolled up: build the lines above the cache, if they are few.
            var above: [Line] = []
            var pos: Int? = start
            while let p = pos, p < first.start, above.count < count { let l = makeLine(view, p); above.append(l); pos = l.next }
            if pos == first.start { lines = above + lines } else { lines = above }
        } else {
            lines = []
        }
        if lines.isEmpty { lines.append(makeLine(view, start)) }
        if lines.count > count { lines.removeLast(lines.count - count) }
        while lines.count < count, let next = lines.last?.next { lines.append(makeLine(view, next)) }
    }

    private func index(of start: Int) -> Int? {
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].start < start { lo = mid + 1 } else { hi = mid }
        }
        return lo < lines.count && lines[lo].start == start ? lo : nil
    }

    /// Runs and match marks of the line at `start`, from at most `columns` bytes of it.
    private func makeLine(_ view: EditorView, _ start: Int) -> Line {
        let tree = view.tree
        let (end, next) = view.lineBounds(start)
        let cols = columns(view)
        let clipped = start..<min(end, start + cols * 2)
        // Syntax kinds of the clipped bytes; a run also ends where the kind changes.
        let kinds = highlights?.kinds(line: start, end: end).map { $0.prefix(clipped.count) }
        var runs: [UInt32] = []
        var runKinds: [HighlightKind] = []
        var col = 0, runStart = -1, i = 0
        var runKind = HighlightKind.plain
        var colOfByte: [UInt16] = []
        colOfByte.reserveCapacity(clipped.count + 1)
        func endRun() {
            runs.append(UInt32(runStart) << 16 | UInt32(min(col, cols) - runStart))
            if kinds != nil { runKinds.append(runKind) }
            runStart = -1
        }
        tree.forEachChunk(in: clipped) { chunk in
            for b in chunk {
                colOfByte.append(UInt16(min(col, 0xFFFF)))
                let k = kinds.map { $0[$0.startIndex + i] } ?? .plain
                i += 1
                if UTF8Util.isContinuation(b) { continue }
                if col >= cols { return false }
                let blank = b == 32 || b == 9 || b == 13
                if blank {
                    if runStart >= 0 { endRun() }
                } else if runStart < 0 {
                    runStart = col
                    runKind = k
                } else if k != runKind {
                    endRun()
                    runStart = col
                    runKind = k
                }
                col += b == 9 ? Self.tabColumns - col % Self.tabColumns : 1
            }
            return true
        }
        if runStart >= 0 { endRun() }
        var marks: [UInt32] = []
        if let search = view.findHighlight, let found = search.matches(in: tree, ranges: [clipped], limit: 64)?.first {
            for m in found {
                let a = m.lowerBound - start, b = m.upperBound - start
                guard a < colOfByte.count else { break }
                let ca = Int(colOfByte[a]), cb = b < colOfByte.count ? Int(colOfByte[b]) : ca + 1
                marks.append(UInt32(ca) << 16 | UInt32(max(1, cb - ca)))
            }
        }
        return Line(start: start, next: next, runs: runs, runKinds: runKinds, marks: marks)
    }

    // MARK: Mouse

    /// Document line under a point of the strip, from the last frame's placement.
    /// Points per line in the strip.
    private func lineHeight(_ view: EditorView) -> CGFloat { Self.linePixels / view.scale }

    /// The viewport box for the current scroll position (y and height in view points).
    func box(_ view: EditorView) -> (y: CGFloat, height: CGFloat) {
        let lh = lineHeight(view)
        let p = place(view)
        let y = view.tree.newlinesKnown ? (CGFloat(p.top - p.first) + view.yOffset / view.style.rowHeight) * lh : 0
        return (y, view.bounds.height / view.style.rowHeight * lh)
    }

    /// The top line (with a fraction) that puts the viewport box at `y`: the inverse of `place`, so a dragged box
    /// follows the pointer like a scroller knob.
    func topLine(forBoxAt y: CGFloat, in view: EditorView) -> Double {
        let tree = view.tree
        let lh = lineHeight(view)
        let cap = capacity(view)
        let viewRows = max(1, Int(view.bounds.height / view.style.rowHeight))
        let total = tree.newlineCount + 1
        let t: Double
        if total <= cap {
            t = Double(y / lh)
        } else {
            let travel = Double(max(1, cap - viewRows)) * Double(lh)
            t = Double(y) / travel * Double(max(1, total - viewRows))
        }
        return min(max(0, t), Double(max(0, total - viewRows)))
    }

    func line(at point: NSPoint, in view: EditorView) -> Int {
        let k = Int((point.y * view.scale / Self.linePixels).rounded(.down))
        return max(0, firstLine + k)
    }
}
