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

/// One undo step: the snapshots before and after (structural sharing, so steps are cheap) and the selections.
public struct UndoStep: Sendable {
    public var before: PieceTree
    public var after: PieceTree
    public var selectionBefore: Selection
    public var selectionAfter: Selection
    public let name: String
    /// Owner state to restore with the text (a reload's encoding and line endings); opaque to the buffer.
    public var stateBefore: (any Sendable)? = nil
    public var stateAfter: (any Sendable)? = nil
}

/// Document text plus a single selection (multiple cursors are Phase 4), undo/redo and the saved snapshot.
/// Main-actor owned; `tree` is the snapshot handed to background work.
public final class EditBuffer {
    public private(set) var tree: PieceTree
    private var sel: Selection
    /// Bumped on every text change (edits, undo, redo).
    public private(set) var version = 0
    public private(set) var undoStack: [UndoStep] = []
    public private(set) var redoStack: [UndoStep] = []
    /// The open coalescing group: kind and caret after its last edit.
    private var group: (kind: EditKind, caret: Int)?
    /// Snapshot that matches the file on disk; the buffer is dirty when `tree` is a different snapshot.
    public private(set) var savedTree: PieceTree

    public init(tree: PieceTree) {
        self.tree = tree
        savedTree = tree
        sel = Selection(caret: 0)
    }

    /// Setting the selection closes the open undo group.
    public var selection: Selection {
        get { sel }
        set { sel = newValue; group = nil }
    }

    public var isDirty: Bool { !tree.isIdentical(to: savedTree) }
    public func markSaved() { savedTree = tree }
    /// `snapshot` was written to the file (a background save: the text may have changed since).
    public func markSaved(_ snapshot: PieceTree) { savedTree = snapshot }

    /// Starts over with `newTree` as the saved text and no undo history (a document finished loading).
    public func reset(to newTree: PieceTree) {
        tree = newTree
        savedTree = newTree
        sel = Selection(caret: 0)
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

    /// Replaces `range` (default: the selection) with `bytes`; the caret goes after them unless `selectionAfter`.
    public func replace(_ range: Range<Int>? = nil, with bytes: some Collection<UInt8>, kind: EditKind = .other,
                        name: String? = nil, selectionAfter: Selection? = nil) {
        let r = range ?? sel.range
        let b = Array(bytes)
        if r.isEmpty && b.isEmpty { return }
        let before = tree, selBefore = sel
        tree = tree.replacing(r, with: b)
        sel = selectionAfter ?? Selection(caret: r.lowerBound + b.count)
        version += 1
        redoStack.removeAll()
        if let g = group, g.kind == kind, kind != .other, r.lowerBound == g.caret || r.upperBound == g.caret,
           !undoStack.isEmpty {
            undoStack[undoStack.count - 1].after = tree
            undoStack[undoStack.count - 1].selectionAfter = sel
        } else {
            let label = name ?? (kind == .typing ? "Typing" : kind == .other ? "Edit" : "Delete")
            undoStack.append(UndoStep(before: before, after: tree, selectionBefore: selBefore, selectionAfter: sel, name: label))
        }
        // A new line ends a typing run, so undo takes back a line at a time.
        group = kind == .other || (kind == .typing && (b.contains(10) || b.contains(13))) ? nil : (kind, sel.head)
    }

    public func insert(_ text: String) { replace(with: Array(text.utf8), kind: .typing) }

    /// Replaces the whole text with `newTree` as one undo step (reload from disk). Not a coalescing edit.
    /// `stateBefore`/`stateAfter` are stored in the step for the owner to restore on undo and redo.
    public func replaceAll(with newTree: PieceTree, name: String,
                           stateBefore: (any Sendable)? = nil, stateAfter: (any Sendable)? = nil) {
        let before = tree, selBefore = sel
        tree = newTree
        let n = newTree.byteCount
        sel = Selection(anchor: min(sel.anchor, n), head: min(sel.head, n))
        version += 1
        redoStack.removeAll()
        group = nil
        undoStack.append(UndoStep(before: before, after: tree, selectionBefore: selBefore, selectionAfter: sel, name: name,
                                  stateBefore: stateBefore, stateAfter: stateAfter))
    }

    @discardableResult
    public func undo() -> Bool {
        guard let s = undoStack.popLast() else { return false }
        tree = s.before
        sel = s.selectionBefore
        redoStack.append(s)
        version += 1
        group = nil
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let s = redoStack.popLast() else { return false }
        tree = s.after
        sel = s.selectionAfter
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

    public func deleteBackward() {
        if !sel.isEmpty { return replace(with: [], kind: .other, name: "Delete") }
        let h = sel.head
        guard h > 0 else { return }
        replace(previousCaret(before: h)..<h, with: [], kind: .deleteBackward)
    }

    public func deleteForward() {
        if !sel.isEmpty { return replace(with: [], kind: .other, name: "Delete") }
        let h = sel.head
        guard h < tree.byteCount else { return }
        replace(h..<nextCaret(after: h), with: [], kind: .deleteForward)
    }

    /// Deletes from the caret to `target` (word or line deletes), or the selection if there is one.
    public func delete(to target: Int) {
        if !sel.isEmpty { return replace(with: [], kind: .other, name: "Delete") }
        let t = min(max(target, 0), tree.byteCount)
        guard t != sel.head else { return }
        replace(min(t, sel.head)..<max(t, sel.head), with: [], kind: .other, name: "Delete")
    }

    // MARK: Moving

    public func moveLeft(extend: Bool = false) {
        if !extend && !sel.isEmpty { return setCaret(sel.range.lowerBound) }
        move(to: sel.head > 0 ? previousCaret(before: sel.head) : 0, extend: extend)
    }

    public func moveRight(extend: Bool = false) {
        if !extend && !sel.isEmpty { return setCaret(sel.range.upperBound) }
        move(to: sel.head < tree.byteCount ? nextCaret(after: sel.head) : tree.byteCount, extend: extend)
    }

    public func move(to offset: Int, extend: Bool) {
        let o = min(max(offset, 0), tree.byteCount)
        selection = extend ? Selection(anchor: sel.anchor, head: o) : Selection(caret: o)
    }

    public func setCaret(_ offset: Int) { move(to: offset, extend: false) }

    /// Caret stops are grapheme boundaries; CR LF counts as one.
    public func previousCaret(before offset: Int) -> Int {
        TextWindow(tree: tree, around: offset, radius: 64).previousGrapheme(beforeByte: offset)
    }

    public func nextCaret(after offset: Int) -> Int {
        TextWindow(tree: tree, around: offset, radius: 64).nextGrapheme(afterByte: offset)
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
