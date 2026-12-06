/// A selection as byte offsets; `head` is where the caret is.
public struct Selection: Equatable, Sendable {
    public var anchor: Int
    public var head: Int

    public init(anchor: Int, head: Int) { self.anchor = anchor; self.head = head }
    public init(caret: Int) { self.init(anchor: caret, head: caret) }

    public var range: Range<Int> { min(anchor, head)..<max(anchor, head) }
    public var isEmpty: Bool { anchor == head }
}

/// How an edit groups for undo. Consecutive edits of the same non-`other` kind at the caret coalesce into one
/// undo step until the selection is moved (PLAN 3.2: transactions).
public enum EditKind: Equatable, Sendable {
    case typing
    case deleteBackward
    case deleteForward
    case other
}

/// Selections of a buffer (PLAN 3.4 multiple cursors): sorted by start, never overlapping. `primary` is the one the
/// view follows (input method, scrolling, status bar); it is the most recently added.
public struct SelectionSet: Equatable, Sendable {
    public private(set) var all: [Selection]
    public private(set) var primary: Int

    public init(_ s: Selection) { all = [s]; primary = 0 }

    /// Sorts and merges `selections`; `primary` is an index into the input.
    public init(_ selections: [Selection], primary: Int) {
        precondition(!selections.isEmpty && selections.indices.contains(primary))
        if selections.count == 1 { all = selections; self.primary = 0; return }
        let order = selections.indices.sorted {
            let a = selections[$0].range, b = selections[$1].range
            return a.lowerBound != b.lowerBound ? a.lowerBound < b.lowerBound : a.upperBound < b.upperBound
        }
        var out: [Selection] = []
        out.reserveCapacity(selections.count)
        var p = 0
        for i in order {
            let s = selections[i]
            if let last = out.last {
                let a = last.range, b = s.range
                // Overlapping ranges merge, and so do equal carets; a caret touching a selection's edge stays.
                if b.lowerBound < a.upperBound || (a.isEmpty && b.isEmpty && a.lowerBound == b.lowerBound) {
                    let lo = a.lowerBound, hi = max(a.upperBound, b.upperBound)
                    let forward = last.head >= last.anchor
                    out[out.count - 1] = forward ? Selection(anchor: lo, head: hi) : Selection(anchor: hi, head: lo)
                    if i == primary { p = out.count - 1 }
                    continue
                }
            }
            if i == primary { p = out.count }
            out.append(s)
        }
        all = out
        self.primary = p
    }

    public var main: Selection { all[primary] }
    public var count: Int { all.count }

    /// Indices of selections that intersect or touch `range` (binary search: rendering asks per visible row).
    public func indices(touching range: Range<Int>) -> Range<Int> {
        var lo = 0, hi = all.count
        while lo < hi {                 // first selection whose end reaches the range
            let mid = (lo + hi) / 2
            if all[mid].range.upperBound < range.lowerBound { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < all.count, all[end].range.lowerBound <= range.upperBound { end += 1 }
        return lo..<end
    }
}

/// One undo step: the snapshots before and after (structural sharing, so steps are cheap) and the selections.
public struct UndoStep: Sendable {
    public var before: PieceTree
    public var after: PieceTree
    public var selectionsBefore: SelectionSet
    public var selectionsAfter: SelectionSet
    public let name: String
    /// Owner state to restore with the text (a reload's encoding and line endings); opaque to the buffer.
    public var stateBefore: (any Sendable)? = nil
    public var stateAfter: (any Sendable)? = nil
}

/// Edits applied together: sorted, non-overlapping ranges and their new lengths, with offset mapping.
public struct EditMap: Sendable {
    public let ranges: [Range<Int>]
    public let lengths: [Int]
    /// Sum of length changes of edits before edit i.
    private let shiftBefore: [Int]

    init(ranges: [Range<Int>], lengths: [Int]) {
        self.ranges = ranges
        self.lengths = lengths
        var shifts: [Int] = []
        shifts.reserveCapacity(ranges.count + 1)
        var acc = 0
        for i in ranges.indices { shifts.append(acc); acc += lengths[i] - ranges[i].count }
        shifts.append(acc)
        shiftBefore = shifts
    }

    /// New start of edit `i`.
    public func newStart(_ i: Int) -> Int { ranges[i].lowerBound + shiftBefore[i] }

    /// Where old offset `o` is after the edits: unchanged before an edit's start, at the end of the replacement
    /// inside it, shifted after it.
    public func map(_ o: Int) -> Int {
        var lo = 0, hi = ranges.count
        while lo < hi {                 // first edit ending after o (or an insertion at o)
            let mid = (lo + hi) / 2
            if ranges[mid].upperBound < o || (ranges[mid].upperBound == o && !ranges[mid].isEmpty) { lo = mid + 1 } else { hi = mid }
        }
        if lo < ranges.count, ranges[lo].lowerBound < o { return newStart(lo) + lengths[lo] }
        return o + shiftBefore[lo]
    }
}

/// Document text plus its selections (one or more cursors), undo/redo and the saved snapshot.
/// Main-actor owned; `tree` is the snapshot handed to background work.
public final class EditBuffer {
    public private(set) var tree: PieceTree
    private var sels: SelectionSet
    /// Bumped on every text change (edits, undo, redo).
    public private(set) var version = 0
    public private(set) var undoStack: [UndoStep] = []
    public private(set) var redoStack: [UndoStep] = []
    /// The open coalescing group: kind and carets after its last edit.
    private var group: (kind: EditKind, carets: [Int])?
    /// Snapshot that matches the file on disk; the buffer is dirty when `tree` is a different snapshot.
    public private(set) var savedTree: PieceTree

    public init(tree: PieceTree) {
        self.tree = tree
        savedTree = tree
        sels = SelectionSet(Selection(caret: 0))
    }

    /// The primary selection. Setting it leaves a single selection and closes the open undo group.
    public var selection: Selection {
        get { sels.main }
        set { selections = SelectionSet(newValue) }
    }

    /// All selections. Setting closes the open undo group.
    public var selections: SelectionSet {
        get { sels }
        set { sels = newValue; group = nil }
    }

    public var hasMultipleSelections: Bool { sels.count > 1 }

    public func setSelections(_ s: [Selection], primary: Int) { selections = SelectionSet(s, primary: primary) }

    /// Adds a selection and makes it primary.
    public func addSelection(_ s: Selection) { setSelections(sels.all + [s], primary: sels.count) }

    public var isDirty: Bool { !tree.isIdentical(to: savedTree) }
    public func markSaved() { savedTree = tree }
    /// `snapshot` was written to the file (a background save: the text may have changed since).
    public func markSaved(_ snapshot: PieceTree) { savedTree = snapshot }

    /// Starts over with `newTree` as the saved text and no undo history (a document finished loading).
    public func reset(to newTree: PieceTree) {
        tree = newTree
        savedTree = newTree
        sels = SelectionSet(Selection(caret: 0))
        undoStack.removeAll()
        redoStack.removeAll()
        group = nil
        version += 1
    }

    /// Replaces the snapshot `old` with `new`, which has the same text over other sources (PLAN 3.2: after a save
    /// the tree is rebuilt over a clone of the saved file). Every reference to `old` (current, saved, undo and redo)
    /// moves to `new`, so dirty state and undo behave as before. The version is unchanged: the text is the same.
    public func rebase(_ old: PieceTree, to new: PieceTree) {
        precondition(old.byteCount == new.byteCount)
        func map(_ t: PieceTree) -> PieceTree { t.isIdentical(to: old) ? new : t }
        tree = map(tree)
        savedTree = map(savedTree)
        undoStack = undoStack.map { var s = $0; s.before = map(s.before); s.after = map(s.after); return s }
        redoStack = redoStack.map { var s = $0; s.before = map(s.before); s.after = map(s.after); return s }
    }
    /// The text does not match the file (restored hot-exit snapshot): dirty until saved.
    public func markUnsaved() { savedTree = PieceTree([UInt8]()) }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var undoName: String? { undoStack.last?.name }
    public var redoName: String? { redoStack.last?.name }

    // MARK: Editing

    /// Applies `ranges` (sorted; overlapping ones are merged, keeping the first replacement) replaced by
    /// `arena[slices[i]]` as one undo step, or as part of the open group of the same `kind`. `after` computes
    /// the new selections from the applied edits.
    @discardableResult
    public func apply(_ ranges: [Range<Int>], arena: [UInt8], slices: [Range<Int>], kind: EditKind = .other,
                      name: String? = nil, after: (EditMap) -> SelectionSet) -> EditMap? {
        var rs: [Range<Int>] = [], ss: [Range<Int>] = []
        rs.reserveCapacity(ranges.count)
        ss.reserveCapacity(ranges.count)
        for (r, s) in zip(ranges, slices) {
            if let last = rs.last, r.lowerBound < last.upperBound || (r.isEmpty && last.isEmpty && r.lowerBound == last.lowerBound) {
                rs[rs.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
                continue
            }
            precondition(rs.last.map { r.lowerBound >= $0.upperBound } ?? true, "edits must be sorted")
            rs.append(r)
            ss.append(s)
        }
        var effective = false
        for (r, s) in zip(rs, ss) where !r.isEmpty || !s.isEmpty { effective = true; break }
        guard effective else { return nil }
        let before = tree, selBefore = sels
        tree = tree.replacing(rs, arena: arena, slices: ss)
        let map = EditMap(ranges: rs, lengths: ss.map(\.count))
        sels = after(map)
        version += 1
        redoStack.removeAll()
        let carets = sels.all.map(\.head)
        if let g = group, g.kind == kind, kind != .other, !undoStack.isEmpty, g.carets.count == rs.count,
           zip(rs, g.carets).allSatisfy({ $0.lowerBound == $1 || $0.upperBound == $1 }) {
            undoStack[undoStack.count - 1].after = tree
            undoStack[undoStack.count - 1].selectionsAfter = sels
        } else {
            let label = name ?? (kind == .typing ? "Typing" : kind == .other ? "Edit" : "Delete")
            undoStack.append(UndoStep(before: before, after: tree, selectionsBefore: selBefore, selectionsAfter: sels, name: label))
        }
        // A new line ends a typing run, so undo takes back a line at a time.
        let newline = kind == .typing && ss.contains { s in arena[s].contains(10) || arena[s].contains(13) }
        group = kind == .other || newline ? nil : (kind, carets)
        return map
    }

    /// Replaces `range` (default: every selection) with `bytes`; carets go after the inserted bytes. With an explicit
    /// range the result is a single selection (`selectionAfter`, or a caret after the bytes).
    public func replace(_ range: Range<Int>? = nil, with bytes: some Collection<UInt8>, kind: EditKind = .other,
                        name: String? = nil, selectionAfter: Selection? = nil) {
        let b = Array(bytes)
        guard let r = range else {
            if sels.count == 1, let selectionAfter {
                apply([sels.main.range], arena: b, slices: [0..<b.count], kind: kind, name: name) { _ in SelectionSet(selectionAfter) }
                return
            }
            return replaceSelections(with: b, kind: kind, name: name)
        }
        apply([r], arena: b, slices: [0..<b.count], kind: kind, name: name) { m in
            SelectionSet(selectionAfter ?? Selection(caret: m.newStart(0) + b.count))
        }
    }

    /// Replaces every selection with `bytes` (typing at all cursors).
    public func replaceSelections(with bytes: [UInt8], kind: EditKind = .typing, name: String? = nil) {
        let n = bytes.count
        apply(sels.all.map(\.range), arena: bytes, slices: Array(repeating: 0..<n, count: sels.count), kind: kind,
              name: name) { m in Self.caretsAfter(m, primary: self.sels.primary) }
    }

    /// Replaces selection i with `texts[i]` (pasting one line per cursor).
    public func replaceSelections(withEach texts: [[UInt8]], kind: EditKind = .other, name: String? = nil) {
        precondition(texts.count == sels.count)
        var arena: [UInt8] = [], slices: [Range<Int>] = []
        for t in texts { slices.append(arena.count..<(arena.count + t.count)); arena.append(contentsOf: t) }
        apply(sels.all.map(\.range), arena: arena, slices: slices, kind: kind, name: name) { m in
            Self.caretsAfter(m, primary: self.sels.primary)
        }
    }

    /// Replaces `range` at the primary selection (an input method's marked text) and keeps the other selections where
    /// their text is.
    public func replacePrimary(_ range: Range<Int>, with bytes: [UInt8], kind: EditKind = .typing, selectionAfter: Selection) {
        let p = sels.primary
        let others = sels.all
        apply([range], arena: bytes, slices: [0..<bytes.count], kind: kind) { m in
            var all = others.map { Selection(anchor: m.map($0.anchor), head: m.map($0.head)) }
            all[p] = selectionAfter
            return SelectionSet(all, primary: p)
        }
    }

    /// Replaces `range` at the primary selection and, with the same bytes, `other(s)` for every other selection
    /// (input method commit mirrored to all cursors, PLAN 3.5). Carets go after the inserted bytes.
    public func replaceMirrored(primary range: Range<Int>, others: (Selection) -> Range<Int>, with bytes: [UInt8],
                                kind: EditKind = .typing) {
        let p = sels.primary
        var edits = sels.all.enumerated().map { i, s in i == p ? range : others(s) }
        let primaryRange = edits[p]
        edits.sort { $0.lowerBound != $1.lowerBound ? $0.lowerBound < $1.lowerBound : $0.upperBound < $1.upperBound }
        let n = bytes.count
        apply(edits, arena: bytes, slices: Array(repeating: 0..<n, count: edits.count), kind: kind) { m in
            var carets: [Selection] = [], primary = 0
            for i in m.ranges.indices {
                if m.ranges[i].lowerBound <= primaryRange.lowerBound && primaryRange.upperBound <= m.ranges[i].upperBound { primary = i }
                carets.append(Selection(caret: m.newStart(i) + n))
            }
            return SelectionSet(carets, primary: primary)
        }
    }

    /// Carets after the replacement of each edit; the primary is the edit that replaced the primary selection.
    private static func caretsAfter(_ m: EditMap, primary: Int) -> SelectionSet {
        let carets = m.ranges.indices.map { Selection(caret: m.newStart($0) + m.lengths[$0]) }
        return SelectionSet(carets, primary: min(primary, carets.count - 1))
    }

    public func insert(_ text: String) { replace(with: Array(text.utf8), kind: .typing) }

    /// Replaces the whole text with `newTree` as one undo step (reload from disk, replace all). Not a coalescing
    /// edit. `stateBefore`/`stateAfter` are stored in the step for the owner to restore on undo and redo.
    public func replaceAll(with newTree: PieceTree, name: String, selectionAfter: Selection? = nil,
                           stateBefore: (any Sendable)? = nil, stateAfter: (any Sendable)? = nil) {
        let before = tree, selBefore = sels
        tree = newTree
        let n = newTree.byteCount
        let main = selectionAfter ?? sels.main
        sels = SelectionSet(Selection(anchor: min(main.anchor, n), head: min(main.head, n)))
        version += 1
        redoStack.removeAll()
        group = nil
        undoStack.append(UndoStep(before: before, after: tree, selectionsBefore: selBefore, selectionsAfter: sels, name: name,
                                  stateBefore: stateBefore, stateAfter: stateAfter))
    }

    @discardableResult
    public func undo() -> Bool {
        guard let s = undoStack.popLast() else { return false }
        tree = s.before
        sels = s.selectionsBefore
        redoStack.append(s)
        version += 1
        group = nil
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let s = redoStack.popLast() else { return false }
        tree = s.after
        sels = s.selectionsAfter
        undoStack.append(s)
        version += 1
        group = nil
        return true
    }

    /// Once the line index for `source` is ready, every snapshot over it (current, saved, undo and redo) gets the
    /// newline counts. Shared snapshots stay shared. `known` maps a snapshot already indexed off the main thread.
    public func applyNewlineCounts(_ counts: [UInt32], source: ByteSource, known: (PieceTree, PieceTree)? = nil) {
        var memo: [ObjectIdentifier: PieceTree] = [:]
        if let (from, to) = known { memo[ObjectIdentifier(from.root)] = to }
        func map(_ t: PieceTree) -> PieceTree {
            if t.newlinesKnown || t.original !== source { return t }
            if let m = memo[ObjectIdentifier(t.root)] { return m }
            let n = t.withNewlineCounts(counts)
            memo[ObjectIdentifier(t.root)] = n
            return n
        }
        tree = map(tree)
        savedTree = map(savedTree)
        func mapSteps(_ steps: [UndoStep]) -> [UndoStep] {
            steps.map { var s = $0; s.before = map(s.before); s.after = map(s.after); return s }
        }
        undoStack = mapSteps(undoStack)
        redoStack = mapSteps(redoStack)
    }

    /// Deletes, at every selection, the selection itself or (for a caret) `caretRange(head)`. Carets end at the
    /// start of what was deleted. Deletions of a selection close the undo group; caret deletes coalesce by `kind`.
    public func deleteSelections(kind: EditKind, name: String? = nil, _ caretRange: (Int) -> Range<Int>?) {
        let anySelected = sels.all.contains { !$0.isEmpty }
        let ranges = sels.all.map { s -> Range<Int> in
            if !s.isEmpty { return s.range }
            return caretRange(s.head) ?? s.head..<s.head
        }
        let k: EditKind = anySelected ? .other : kind
        let p = sels.primary
        apply(ranges, arena: [], slices: Array(repeating: 0..<0, count: ranges.count), kind: k,
              name: anySelected ? (name ?? "Delete") : name) { m in
            SelectionSet(ranges.map { Selection(caret: m.map($0.lowerBound)) }, primary: p)
        }
    }

    public func deleteBackward() {
        deleteSelections(kind: .deleteBackward) { h in h > 0 ? self.previousCaret(before: h)..<h : nil }
    }

    public func deleteForward() {
        deleteSelections(kind: .deleteForward) { h in h < self.tree.byteCount ? h..<self.nextCaret(after: h) : nil }
    }

    /// Deletes from each caret to `target(head)` (word or line deletes), or each selection.
    public func delete(to target: (Int) -> Int) {
        let n = tree.byteCount
        deleteSelections(kind: .other, name: "Delete") { h in
            let t = min(max(target(h), 0), n)
            return t == h ? nil : min(t, h)..<max(t, h)
        }
    }

    public func delete(to target: Int) { delete(to: { _ in target }) }

    // MARK: Moving

    /// Moves every selection: `f` gives its new head; without `extend` the selection collapses to a caret there.
    public func moveSelections(extend: Bool, _ f: (Selection) -> Int) {
        let n = tree.byteCount
        let moved = sels.all.map { s -> Selection in
            let h = min(max(f(s), 0), n)
            return extend ? Selection(anchor: s.anchor, head: h) : Selection(caret: h)
        }
        selections = SelectionSet(moved, primary: sels.primary)
    }

    public func moveLeft(extend: Bool = false) {
        moveSelections(extend: extend) { s in
            if !extend && !s.isEmpty { return s.range.lowerBound }
            return s.head > 0 ? self.previousCaret(before: s.head) : 0
        }
    }

    public func moveRight(extend: Bool = false) {
        let n = tree.byteCount
        moveSelections(extend: extend) { s in
            if !extend && !s.isEmpty { return s.range.upperBound }
            return s.head < n ? self.nextCaret(after: s.head) : n
        }
    }

    /// Single selection: moves the primary head to `offset` (clicks, jumps); other selections are dropped.
    public func move(to offset: Int, extend: Bool) {
        let o = min(max(offset, 0), tree.byteCount)
        let s = sels.main
        selection = extend ? Selection(anchor: s.anchor, head: o) : Selection(caret: o)
    }

    public func setCaret(_ offset: Int) { move(to: offset, extend: false) }

    /// Caret stops are grapheme boundaries; CR LF counts as one.
    /// ASCII fast path (many cursors): an ASCII byte other than CR/LF next to ASCII is its own grapheme.
    public func previousCaret(before offset: Int) -> Int {
        if offset >= 2 {
            let a = tree.byte(at: offset - 1)
            if a < 0x80, a != 10, a != 13, tree.byte(at: offset - 2) < 0x80,
               offset == tree.byteCount || tree.byte(at: offset) < 0x80 { return offset - 1 }
        }
        return TextWindow(tree: tree, around: offset, radius: 64).previousGrapheme(beforeByte: offset)
    }

    public func nextCaret(after offset: Int) -> Int {
        if offset + 1 < tree.byteCount {
            let a = tree.byte(at: offset), b = tree.byte(at: offset + 1)
            if a < 0x80, b < 0x80, a != 13 { return offset + 1 }
        }
        return TextWindow(tree: tree, around: offset, radius: 64).nextGrapheme(afterByte: offset)
    }

    // MARK: Words

    static let wordRadius = 2048

    /// Character class for word movement: 0 whitespace, 1 word (letters, digits, marks, `_`), 2 other.
    static func wordClass(_ u: UInt16) -> Int {
        if u == 32 || u == 9 || u == 10 || u == 13 || u == 0xA0 || u == 0x3000 { return 0 }
        if (0xD800...0xDFFF).contains(u) { return 1 }
        guard let s = Unicode.Scalar(u) else { return 2 }
        if u == 95 { return 1 }
        let p = s.properties
        if p.isAlphabetic || p.numericType != nil { return 1 }
        switch p.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber: return 1
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: return 0
        default: return 2
        }
    }

    /// End of the next word after `offset` (skips non-word characters, then word characters), as macOS does.
    public func wordEnd(after offset: Int) -> Int {
        let w = TextWindow(tree: tree, around: offset, radius: Self.wordRadius)
        var u = w.utf16Offset(forByte: offset)
        while u < w.length, Self.wordClass(w.utf16[u]) != 1 { u += 1 }
        while u < w.length, Self.wordClass(w.utf16[u]) == 1 { u += 1 }
        return w.byteOffset(forUTF16: u)
    }

    /// Start of the word before `offset`.
    public func wordStart(before offset: Int) -> Int {
        let w = TextWindow(tree: tree, around: offset, radius: Self.wordRadius)
        var u = w.utf16Offset(forByte: offset)
        while u > 0, Self.wordClass(w.utf16[u - 1]) != 1 { u -= 1 }
        while u > 0, Self.wordClass(w.utf16[u - 1]) == 1 { u -= 1 }
        return w.byteOffset(forUTF16: u)
    }

    /// The run of same-class characters at `offset` (double-click selection).
    public func wordRange(at offset: Int) -> Range<Int> {
        let w = TextWindow(tree: tree, around: offset, radius: Self.wordRadius)
        guard w.length > 0 else { return offset..<offset }
        let u = w.utf16Offset(forByte: offset)
        let at = u < w.length ? u : u - 1
        let c = Self.wordClass(w.utf16[at])
        var lo = at, hi = at + 1
        while lo > 0, Self.wordClass(w.utf16[lo - 1]) == c { lo -= 1 }
        while hi < w.length, Self.wordClass(w.utf16[hi]) == c { hi += 1 }
        return w.byteOffset(forUTF16: lo)..<w.byteOffset(forUTF16: hi)
    }

    // MARK: Status

    /// Columns are counted only this far from the line start; beyond it the column is unknown.
    public static let columnScanLimit = 1 << 20

    /// 1-based line (nil until the line index is ready) and column in code points (nil in giant lines).
    public func lineAndColumn(at offset: Int) -> (line: Int?, column: Int?) {
        let line = tree.newlinesKnown ? tree.newlines(before: offset) + 1 : nil
        guard let start = tree.lineStart(containing: offset), offset - start <= Self.columnScanLimit else { return (line, nil) }
        return (line, tree.scalarCount(start..<offset) + 1)
    }
}

extension PieceTree {
    /// Number of code points in `range` (bytes that are not UTF-8 continuation bytes).
    public func scalarCount(_ range: Range<Int>) -> Int {
        var n = 0
        forEachChunk(in: range) { chunk in
            for b in chunk where b & 0xC0 != 0x80 { n += 1 }
            return true
        }
        return n
    }
}
