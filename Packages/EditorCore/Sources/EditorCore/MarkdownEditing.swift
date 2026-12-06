/// Markdown editing aids (PLAN 6): list continuation, indenting and renumbering, emphasis toggles, links,
/// heading levels and task checkboxes. Each command is one undo step; commands that do not apply return false so
/// the caller can fall back to the plain key behaviour.
///
/// Lines are read through the piece tree a few at a time (at most `scanLines` around the edit), never the whole
/// document, so they cost the same in a 1 KB and a 5 MB file.

/// The structure at the start of a Markdown line: block quote markers, indentation, a list marker and a task box.
/// Offsets are relative to the line start.
public struct MarkdownLinePrefix: Equatable, Sendable {
    public enum Marker: Equatable, Sendable {
        case bullet(UInt8)
        /// Number, its digits' range, and the delimiter (`.` or `)`).
        case ordered(Int, digits: Range<Int>, delimiter: UInt8)
    }

    /// End of the `>` markers (0: not quoted).
    public var quoteEnd = 0
    /// End of the indentation after the quote markers.
    public var indentEnd = 0
    /// Indentation width in columns (tab stops of 4).
    public var indentWidth = 0
    public var marker: Marker?
    /// End of the marker; then the spaces after it up to `markerSpaceEnd`.
    public var markerEnd = 0
    public var markerSpaceEnd = 0
    /// The task box `[ ]` (with the spaces after it), and whether it is checked.
    public var task: Range<Int>?
    public var checked = false
    /// Where the item's text starts.
    public var contentStart = 0

    public var isListItem: Bool { marker != nil }

    /// Column where the item's text starts (indent plus marker and its spaces), for nesting under it.
    public var contentColumn: Int { indentWidth + (markerSpaceEnd - indentEnd) }

    public init() {}

    public init(_ b: some RandomAccessCollection<UInt8>) {
        let a = Array(b)
        let n = a.count
        func isSpace(_ i: Int) -> Bool { i < n && isBlankByte(a[i]) }
        var i = 0
        // Block quote markers: up to 3 spaces, `>`, one optional space; repeated.
        while true {
            var j = i, spaces = 0
            while j < n, a[j] == 32, spaces < 3 { j += 1; spaces += 1 }
            guard j < n, a[j] == 62 else { break }
            j += 1
            if j < n, a[j] == 32 { j += 1 }
            i = j
        }
        quoteEnd = i
        var col = 0
        while isSpace(i) { col = a[i] == 9 ? (col / 4 + 1) * 4 : col + 1; i += 1 }
        indentEnd = i
        indentWidth = col
        contentStart = i
        markerEnd = i
        markerSpaceEnd = i
        guard i < n else { return }
        var m: Marker?
        var end = i
        if a[i] == 45 || a[i] == 42 || a[i] == 43, i + 1 == n || isSpace(i + 1) {
            // `- - -` and `* * *` are thematic breaks, not items.
            let c = a[i]
            let rest = a[i...]
            if c != 43, rest.allSatisfy({ $0 == c || $0 == 32 || $0 == 9 }), rest.count(where: { $0 == c }) >= 3 { return }
            m = .bullet(c)
            end = i + 1
        } else {
            var j = i, value = 0
            while j < n, j - i < 9, a[j] >= 48, a[j] <= 57 { value = value * 10 + Int(a[j] - 48); j += 1 }
            if j > i, j < n, a[j] == 46 || a[j] == 41, j + 1 == n || isSpace(j + 1) {
                m = .ordered(value, digits: i..<j, delimiter: a[j])
                end = j + 1
            }
        }
        guard let m else { return }
        marker = m
        markerEnd = end
        var k = end
        while isSpace(k) { k += 1 }
        markerSpaceEnd = k
        contentStart = k
        if k + 2 < n, a[k] == 91, a[k + 2] == 93, a[k + 1] == 32 || a[k + 1] == 120 || a[k + 1] == 88,
           k + 3 == n || isSpace(k + 3) {
            var e = k + 3
            while isSpace(e) { e += 1 }
            task = k..<e
            checked = a[k + 1] != 32
            contentStart = e
        }
    }
}

/// Space or tab.
private func isBlankByte(_ b: UInt8) -> Bool { b == 32 || b == 9 }

extension EditBuffer {
    /// Lines looked at around an edit (list block bounds, renumbering).
    public static let markdownScanLines = 2000
    /// Bytes of a line read for its prefix.
    static let prefixBytes = 4096

    private struct Line {
        let start: Int
        /// End of the text, before `\r\n` or `\n`.
        let end: Int
        let next: Int?
        /// The text (at most `prefixBytes`).
        let bytes: [UInt8]
        var prefix: MarkdownLinePrefix { MarkdownLinePrefix(bytes) }
        var isBlank: Bool { end - start <= EditBuffer.prefixBytes && bytes.allSatisfy(isBlankByte) }
    }

    private func line(at start: Int) -> Line {
        var end = tree.byteCount, next: Int?
        if case .found(let i) = tree.nextNewline(from: start) {
            end = i > start && tree.byte(at: i - 1) == 13 ? i - 1 : i
            next = i + 1
        }
        return Line(start: start, end: end, next: next, bytes: tree.copyBytes(start..<min(end, start + Self.prefixBytes)))
    }

    private func line(containing o: Int) -> Line? { tree.lineStart(containing: o).map(line(at:)) }

    private func previousLine(_ l: Line) -> Line? {
        guard l.start > 0 else { return nil }
        return line(containing: l.start - 1)
    }

    private func nextLine(_ l: Line) -> Line? { l.next.map(line(at:)) }

    /// Lines touched by any selection (a selection ending at a line start does not touch that line).
    private func touchedLines() -> [Line]? {
        var out: [Line] = []
        for s in selections.all {
            let r = s.range
            let last = r.isEmpty ? r.lowerBound : max(r.lowerBound, r.upperBound - 1)
            guard var l = line(containing: r.lowerBound) else { return nil }
            while true {
                if out.last.map({ $0.start < l.start }) ?? true { out.append(l) }
                guard l.end < last, let n = nextLine(l), out.count < Self.markdownScanLines else { break }
                l = n
            }
        }
        return out
    }

    // MARK: Return

    /// Return in a list item, task or quote (PLAN 6): continues it on a new line (next number, unchecked box), or
    /// ends it when the item is empty (a nested item moves out one level). Ordered items below are renumbered.
    /// False when the caret is not in a list item or quote.
    public func markdownNewline(_ newline: [UInt8]) -> Bool {
        guard selections.count == 1 else { return false }
        let sel = selections.main.range
        guard let l = line(containing: sel.lowerBound), sel.upperBound <= l.end, l.end - l.start <= Self.prefixBytes else { return false }
        let p = l.prefix
        guard p.isListItem || p.quoteEnd > 0, sel.lowerBound >= l.start + p.contentStart else { return false }
        let rest = l.bytes[p.contentStart...]
        if rest.allSatisfy(isBlankByte) {
            if p.isListItem && p.indentWidth > 0 { return indentLines([l], outdent: true, name: "Typing") }
            // End the list (keep the quote) or the quote.
            let from = p.isListItem ? l.start + p.quoteEnd : l.start
            apply([from..<l.end], arena: [], slices: [0..<0], kind: .other, name: "Typing") { _ in SelectionSet(Selection(caret: from)) }
            return true
        }
        var item = Array(l.bytes[..<p.indentEnd])
        if case .bullet(let c) = p.marker { item.append(c) }
        if case .ordered(let n, _, let d) = p.marker { item += Array(String(n + 1).utf8) + [d] }
        item += p.isListItem ? Array(l.bytes[p.markerEnd..<p.markerSpaceEnd]) : []
        if p.isListItem && p.markerSpaceEnd == p.markerEnd { item.append(32) }
        if p.task != nil { item += [91, 32, 93, 32] }
        // Renumber: the new line is the next item of its run, and the items below follow it.
        var edits: [(Range<Int>, [UInt8])] = []
        var newItem = item
        if case .ordered(let number, _, let delimiter) = p.marker {
            let quote = l.bytes[..<p.quoteEnd]
            var lines = listLines(above: l, quote: quote).map { VLine(bytes: $0.bytes, start: $0.start, moved: false) }
            lines.append(VLine(bytes: l.bytes, start: l.start, moved: false))
            let k = lines.count
            lines.append(VLine(bytes: item, start: nil, moved: false))
            var below = l
            while lines.count < 2 * Self.markdownScanLines, let n = nextLine(below), belongsToList(n, quote: quote) {
                lines.append(VLine(bytes: n.bytes, start: n.start, moved: false))
                below = n
            }
            // The next sibling repeats the number ("1. 1. 1."): so does the new item, and `renumber` keeps that
            // style (it reads the style from a run's first two items, here the current line and the new one).
            for v in lines[(k + 1)...] {
                let q = MarkdownLinePrefix(v.bytes)
                if v.bytes[q.quoteEnd...].allSatisfy(isBlankByte) || q.indentWidth > p.indentWidth { continue }
                if q.indentWidth == p.indentWidth, case .ordered(number, _, delimiter) = q.marker {
                    let digits = p.indentEnd..<(p.indentEnd + String(number + 1).utf8.count)
                    lines[k].bytes.replaceSubrange(digits, with: Array(String(number).utf8))
                }
                break
            }
            Self.renumber(&lines, from: k)
            newItem = lines[k].bytes
            edits = lines[(k + 1)...].flatMap { Self.diff($0) }
        }
        let insert = newline + newItem
        edits.insert((sel, insert), at: 0)
        applyEdits(edits, name: "Typing") { m in SelectionSet(Selection(caret: m.newStart(0) + insert.count)) }
        return true
    }

    /// Whether `l` continues a list block quoted with `quote`: a blank line, an item, or indented text.
    private func belongsToList(_ l: Line, quote: ArraySlice<UInt8>) -> Bool {
        let q = l.prefix
        return l.bytes[..<q.quoteEnd] == quote && (l.isBlank || q.isListItem || q.indentWidth > 0)
    }

    /// The lines of the list block above `l`, in document order.
    private func listLines(above l: Line, quote: ArraySlice<UInt8>) -> [Line] {
        var out: [Line] = []
        var l = l
        while out.count < Self.markdownScanLines, let prev = previousLine(l), belongsToList(prev, quote: quote) {
            out.append(prev)
            l = prev
        }
        return out.reversed()
    }

    // MARK: Indent

    /// Tab / Shift-Tab on list items (PLAN 6): nests the touched items under the item above, or moves them out
    /// one level, then renumbers. False when a touched line is not a list item (Tab then inserts a tab).
    public func markdownIndent(outdent: Bool) -> Bool {
        guard let lines = touchedLines(), !lines.isEmpty else { return false }
        guard lines.allSatisfy({ $0.isBlank || $0.prefix.isListItem }), lines.contains(where: { !$0.isBlank }) else { return false }
        _ = indentLines(lines.filter { !$0.isBlank }, outdent: outdent, name: outdent ? "Outdent" : "Indent")
        return true
    }

    /// A line in a list block being rewritten: its current text and, for lines already in the document, where.
    private struct VLine {
        var bytes: [UInt8]
        let start: Int?
        let moved: Bool
        var original: [UInt8]

        init(bytes: [UInt8], start: Int?, moved: Bool) {
            self.bytes = bytes
            self.start = start
            self.moved = moved
            original = bytes
        }
    }

    private func indentLines(_ items: [Line], outdent: Bool, name: String) -> Bool {
        guard let first = items.first else { return false }
        let p = first.prefix
        let quote = first.bytes[..<p.quoteEnd]
        // New indentation of the first item: under the previous item at its level, or out to its parent's.
        var target: Int?
        var l = first
        var scanned = 0
        while scanned < Self.markdownScanLines, let prev = previousLine(l) {
            scanned += 1
            l = prev
            let q = prev.prefix
            if prev.isBlank { continue }
            guard prev.bytes[..<q.quoteEnd] == quote else { break }
            if !q.isListItem { if q.indentWidth == 0 { break } else { continue } }
            if outdent {
                if q.indentWidth < p.indentWidth { target = q.indentWidth; break }
            } else {
                if q.indentWidth == p.indentWidth { target = q.contentColumn; break }
                if q.indentWidth < p.indentWidth { break }
            }
        }
        let newIndent = target ?? (outdent ? 0 : p.contentColumn)
        let delta = newIndent - p.indentWidth
        guard delta != 0 else { return true }

        // The list block: from the first item up while lines belong to a list, and down from the last item.
        let above = listLines(above: first, quote: quote)
        let movedStarts = Set(items.map(\.start))
        var lines = above.map { VLine(bytes: $0.bytes, start: $0.start, moved: false) }
        let firstMoved = lines.count
        l = first
        while true {
            if movedStarts.contains(l.start) {
                let q = l.prefix
                let width = max(0, q.indentWidth + delta)
                let indented = Array(l.bytes[..<q.quoteEnd]) + Array(repeating: 32, count: width) + Array(l.bytes[q.indentEnd...])
                var v = VLine(bytes: l.bytes, start: l.start, moved: true)
                v.bytes = indented                  // `original` stays the document text, for `diff`
                lines.append(v)
            } else {
                lines.append(VLine(bytes: l.bytes, start: l.start, moved: false))
            }
            guard lines.count < 3 * Self.markdownScanLines, let n = nextLine(l) else { break }
            if n.start > items[items.count - 1].start && !belongsToList(n, quote: quote) { break }
            l = n
        }
        Self.renumber(&lines, from: firstMoved)
        let edits = lines.flatMap { Self.diff($0) }
        applyEdits(edits, name: name, after: nil)
        return true
    }

    /// Sets the numbers of ordered items in `lines` (one list block, same quote level): each run of siblings counts
    /// up from its first item's number (1 for a run that a moved line starts); a run whose first two items share a
    /// number keeps that number throughout (the "1. 1. 1." style). Only lines from `from` on are changed.
    private static func renumber(_ lines: inout [VLine], from: Int) {
        struct Run { let indent: Int; let delimiter: UInt8?; var next: Int; var step: Int? }
        var stack: [Run] = []
        for i in lines.indices {
            let p = MarkdownLinePrefix(lines[i].bytes)
            if lines[i].bytes[p.quoteEnd...].allSatisfy(isBlankByte) { continue }
            guard let marker = p.marker else {
                // Text at or left of a run's markers ends it.
                while let top = stack.last, p.indentWidth <= top.indent { stack.removeLast() }
                continue
            }
            while let top = stack.last, top.indent > p.indentWidth { stack.removeLast() }
            guard case .ordered(let n, let digits, let d) = marker else {
                if let top = stack.last, top.indent == p.indentWidth { stack.removeLast() }
                stack.append(Run(indent: p.indentWidth, delimiter: nil, next: 0, step: nil))
                continue
            }
            if var top = stack.last, top.indent == p.indentWidth, top.delimiter == d {
                if top.step == nil { top.step = (lines[i].moved || n != top.next - 1) ? 1 : 0 }
                let want = top.step == 0 ? top.next - 1 : top.next
                if i >= from, want != n {
                    lines[i].bytes.replaceSubrange(digits, with: Array(String(want).utf8))
                }
                top.next = want + 1
                stack[stack.count - 1] = top
            } else {
                if let top = stack.last, top.indent == p.indentWidth { stack.removeLast() }
                var start = n
                if lines[i].moved, i >= from {
                    start = 1
                    if n != 1 { lines[i].bytes.replaceSubrange(digits, with: [49]) }
                }
                stack.append(Run(indent: p.indentWidth, delimiter: d, next: start + 1, step: nil))
            }
        }
    }

    /// The smallest edit turning a document line's original text into its new text (none if unchanged).
    private static func diff(_ v: VLine) -> [(Range<Int>, [UInt8])] {
        guard let start = v.start, v.bytes != v.original else { return [] }
        let a = v.original, b = v.bytes
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        return [((start + p)..<(start + a.count - s), Array(b[p..<(b.count - s)]))]
    }

    /// Applies sorted edits as one undo step. Selections follow the text; a point inside or at an edit moves to its
    /// end (`after` overrides).
    private func applyEdits(_ edits: [(Range<Int>, [UInt8])], name: String, after: ((EditMap) -> SelectionSet)?) {
        guard !edits.isEmpty else { return }
        var arena: [UInt8] = [], slices: [Range<Int>] = []
        for (_, b) in edits { slices.append(arena.count..<(arena.count + b.count)); arena += b }
        let ranges = edits.map(\.0)
        let old = selections
        apply(ranges, arena: arena, slices: slices, kind: .other, name: name) { m in
            if let after { return after(m) }
            // A point inside a replacement moves to its end; at a replacement's start it stays. At an insertion,
            // carets and selection ends move after it, selection starts stay before (the selection grows).
            func map(_ o: Int, left: Bool) -> Int {
                var shift = 0
                for i in m.ranges.indices {
                    let r = m.ranges[i]
                    if r.upperBound < o { shift += m.lengths[i] - r.count; continue }
                    if r.lowerBound > o { break }
                    if r.lowerBound == o && (!r.isEmpty || left) { return m.newStart(i) }
                    return m.newStart(i) + m.lengths[i]
                }
                return o + shift
            }
            return SelectionSet(old.all.map { s in
                if s.isEmpty { return Selection(caret: map(s.head, left: false)) }
                let forward = s.head >= s.anchor
                return Selection(anchor: map(s.anchor, left: forward), head: map(s.head, left: !forward))
            }, primary: old.primary)
        }
    }
    // MARK: Emphasis, code, links

    public enum MarkdownWrap: Sendable {
        case bold, italic, code

        var insert: [UInt8] {
            switch self {
            case .bold: [42, 42]
            case .italic: [95]
            case .code: [96]
            }
        }

        /// Markers recognized when removing.
        var markers: [[UInt8]] {
            switch self {
            case .bold: [[42, 42], [95, 95]]
            case .italic: [[95], [42]]
            case .code: [[96]]
            }
        }
    }

    /// Toggles bold, italic or inline code at every selection (PLAN 6): removes the markers around or just inside
    /// the selection, else wraps it. A caret gets an empty pair with the caret inside (or loses an empty pair).
    public func toggleMarkdownWrap(_ kind: MarkdownWrap) -> Bool {
        let n = tree.byteCount
        guard selections.all.allSatisfy({ $0.range.count <= 1 << 20 }) else { return false }
        var edits: [(Range<Int>, [UInt8])] = []
        var inner: [(offset: Int, length: Int)] = []        // new selection relative to the edit's start
        for s in selections.all {
            let r = s.range
            let text = tree.copyBytes(r)
            let before = tree.copyBytes(max(0, r.lowerBound - 4)..<r.lowerBound)
            let after = tree.copyBytes(r.upperBound..<min(n, r.upperBound + 4))
            var done = false
            for m in kind.markers {
                let k = m.count
                // Markers just inside the selection.
                if text.count >= 2 * k, text.starts(with: m), text.suffix(k).elementsEqual(m),
                   Self.isMarker(m, kind, text.prefix(4), text.suffix(4).reversed()) {
                    let body = Array(text[k..<(text.count - k)])
                    edits.append((r, body))
                    inner.append((0, body.count))
                    done = true
                    break
                }
                // Markers around the selection (or an empty pair around the caret).
                if before.suffix(k).elementsEqual(m), after.prefix(k).elementsEqual(m),
                   Self.isMarker(m, kind, before.reversed(), after) {
                    edits.append(((r.lowerBound - k)..<(r.upperBound + k), text))
                    inner.append((0, text.count))
                    done = true
                    break
                }
            }
            if !done {
                let w = kind.insert
                edits.append((r, w + text + w))
                inner.append((w.count, text.count))
            }
        }
        // Neighbouring selections can claim the same markers (`*a*b*` with `a` and `b` selected); `apply` would
        // merge the overlapping edits and drop text.
        for i in edits.indices.dropFirst() where edits[i].0.lowerBound < edits[i - 1].0.upperBound { return false }
        let p = selections.primary
        applyEdits(edits, name: kind == .bold ? "Bold" : kind == .italic ? "Italic" : "Code") { m in
            SelectionSet(m.ranges.indices.map { i in
                let o = m.newStart(i) + inner[i].offset
                return Selection(anchor: o, head: o + inner[i].length)
            }, primary: min(p, m.ranges.count - 1))
        }
        return true
    }

    /// A single `*`/`_` marker is italic only when not part of a bold pair: the run of marker characters at each
    /// side (read outwards) is 1 or 3 long (`***` is both).
    private static func isMarker(_ m: [UInt8], _ kind: MarkdownWrap, _ open: some Collection<UInt8>,
                                 _ close: some Collection<UInt8>) -> Bool {
        guard kind == .italic else { return true }
        let a = open.prefix { $0 == m[0] }.count, b = close.prefix { $0 == m[0] }.count
        return (a == 1 || a == 3) && a == b
    }

    /// Link (PLAN 6): `[selection]()` with the caret in the parentheses (in the brackets for a caret); a selected URL becomes `[](url)` with the
    /// caret in the brackets; a selected `[text](url)` becomes `text`.
    public func toggleMarkdownLink() -> Bool {
        guard selections.count == 1 else { return false }
        let r = selections.main.range
        guard r.count <= 1 << 16 else { return false }
        let text = tree.copyBytes(r)
        if let t = Self.linkText(text) {
            applyEdits([(r, t)], name: "Link") { m in SelectionSet(Selection(anchor: m.newStart(0), head: m.newStart(0) + t.count)) }
            return true
        }
        if Self.isURL(text) {
            let b: [UInt8] = [91, 93, 40] + text + [41]
            applyEdits([(r, b)], name: "Link") { m in SelectionSet(Selection(caret: m.newStart(0) + 1)) }
        } else {
            let b: [UInt8] = [91] + text + [93, 40, 41]
            let caret = text.isEmpty ? 1 : b.count - 1
            applyEdits([(r, b)], name: "Link") { m in SelectionSet(Selection(caret: m.newStart(0) + caret)) }
        }
        return true
    }

    /// Pasting a URL over a selection makes a link (PLAN 6). False when the paste is not a URL or the selection is
    /// empty, several, or spans lines.
    public func pasteMarkdownLink(_ url: [UInt8]) -> Bool {
        guard selections.count == 1, Self.isURL(url) else { return false }
        let r = selections.main.range
        guard !r.isEmpty, r.count <= 4096 else { return false }
        let text = tree.copyBytes(r)
        guard !text.contains(10), !text.contains(13), !Self.isURL(text) else { return false }
        let b: [UInt8] = [91] + text + [93, 40] + url + [41]
        applyEdits([(r, b)], name: "Paste") { m in SelectionSet(Selection(caret: m.newStart(0) + b.count)) }
        return true
    }

    /// `http(s)://`, `mailto:` or `ftp://` followed by text without spaces.
    public static func isURL(_ b: [UInt8]) -> Bool {
        guard b.count < 4096, !b.contains(where: { $0 <= 32 }) else { return false }
        for scheme in ["http://", "https://", "mailto:", "ftp://"] {
            let s = Array(scheme.utf8)
            if b.count > s.count, b.prefix(s.count).map({ $0 | 0x20 }) == s { return true }
        }
        return false
    }

    /// The text of a selection that is exactly `[text](destination)`.
    private static func linkText(_ b: [UInt8]) -> [UInt8]? {
        guard b.first == 91, b.last == 41, let close = b.firstIndex(of: 93), close + 1 < b.count, b[close + 1] == 40 else { return nil }
        guard !b[(close + 2)..<(b.count - 1)].contains(41) else { return nil }
        return Array(b[1..<close])
    }

    // MARK: Headings and checkboxes

    /// Adds (`delta` 1) or removes (-1) one `#` on every touched line: plain text becomes `# `, `# ` becomes plain;
    /// levels stay within 1–6.
    public func changeMarkdownHeadingLevel(by delta: Int) -> Bool {
        guard let lines = touchedLines() else { return false }
        var edits: [(Range<Int>, [UInt8])] = []
        for l in lines where !l.isBlank {
            let b = l.bytes
            var i = 0
            while i < b.count, i < 3, b[i] == 32 { i += 1 }
            var h = i
            while h < b.count, b[h] == 35 { h += 1 }
            var level = h - i
            if level > 6 || (level > 0 && h < b.count && b[h] != 32 && b[h] != 9) { level = 0; h = i }
            if delta > 0 {
                if level == 0 { edits.append(((l.start + i)..<(l.start + i), [35, 32])) }
                else if level < 6 { edits.append(((l.start + i)..<(l.start + i), [35])) }
            } else if level == 1 {
                var e = h
                while e < b.count, b[e] == 32 || b[e] == 9 { e += 1 }
                edits.append(((l.start + i)..<(l.start + e), []))
            } else if level > 1 {
                edits.append(((l.start + i)..<(l.start + i + 1), []))
            }
        }
        applyEdits(edits, name: "Heading", after: nil)
        return true
    }

    /// Toggles the task box on every touched line (PLAN 6): `[ ]` ↔ `[x]`; a list item without a box gets `[ ] `;
    /// a plain line becomes `- [ ] `.
    public func toggleMarkdownCheckbox() -> Bool {
        guard let lines = touchedLines() else { return false }
        var edits: [(Range<Int>, [UInt8])] = []
        for l in lines where !l.isBlank {
            let p = l.prefix
            if let t = p.task {
                edits.append(((l.start + t.lowerBound + 1)..<(l.start + t.lowerBound + 2), [p.checked ? 32 : 120]))
            } else if p.isListItem {
                let at = l.start + p.markerSpaceEnd
                edits.append((at..<at, p.markerSpaceEnd == p.markerEnd ? [32, 91, 32, 93, 32] : [91, 32, 93, 32]))
            } else {
                let at = l.start + p.indentEnd
                edits.append((at..<at, Array("- [ ] ".utf8)))
            }
        }
        applyEdits(edits, name: "Checkbox", after: nil)
        return true
    }
}
