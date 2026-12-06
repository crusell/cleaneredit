/// A selection as byte offsets; `head` is where the caret is.
public struct Selection: Equatable, Sendable {
    public var anchor: Int
    public var head: Int

    public init(anchor: Int, head: Int) { self.anchor = anchor; self.head = head }
    public init(caret: Int) { self.init(anchor: caret, head: caret) }

    public var range: Range<Int> { min(anchor, head)..<max(anchor, head) }
    public var isEmpty: Bool { anchor == head }
}

/// Document text plus a single selection, with the basic edits of Phase 0 (multiple cursors are Phase 4,
/// undo is Phase 1). Main-actor owned; `tree` is the snapshot handed to background work.
public final class EditBuffer {
    public private(set) var tree: PieceTree
    public var selection: Selection
    /// Bumped on every text change.
    public private(set) var version = 0

    public init(tree: PieceTree) {
        self.tree = tree
        selection = Selection(caret: 0)
    }

    /// Swaps in a tree with the same text (for example once the line index has filled in counts).
    public func replaceTreeKeepingText(_ t: PieceTree) {
        precondition(t.byteCount == tree.byteCount)
        tree = t
    }

    /// Replaces `range` (default: the selection) with `bytes` and puts the caret after them.
    public func replace(_ range: Range<Int>? = nil, with bytes: some Collection<UInt8>) {
        let r = range ?? selection.range
        tree = tree.replacing(r, with: bytes)
        selection = Selection(caret: r.lowerBound + bytes.count)
        version += 1
    }

    public func insert(_ text: String) { replace(with: Array(text.utf8)) }

    public func deleteBackward() {
        if !selection.isEmpty { return replace(with: []) }
        let h = selection.head
        guard h > 0 else { return }
        replace(previousCaret(before: h)..<h, with: [])
    }

    public func deleteForward() {
        if !selection.isEmpty { return replace(with: []) }
        let h = selection.head
        guard h < tree.byteCount else { return }
        replace(h..<nextCaret(after: h), with: [])
    }

    public func moveLeft(extend: Bool = false) {
        if !extend && !selection.isEmpty { return setCaret(selection.range.lowerBound) }
        move(to: selection.head > 0 ? previousCaret(before: selection.head) : 0, extend: extend)
    }

    public func moveRight(extend: Bool = false) {
        if !extend && !selection.isEmpty { return setCaret(selection.range.upperBound) }
        move(to: selection.head < tree.byteCount ? nextCaret(after: selection.head) : tree.byteCount, extend: extend)
    }

    public func move(to offset: Int, extend: Bool) {
        let o = min(max(offset, 0), tree.byteCount)
        selection = extend ? Selection(anchor: selection.anchor, head: o) : Selection(caret: o)
    }

    public func setCaret(_ offset: Int) { move(to: offset, extend: false) }

    /// Caret stops are grapheme boundaries; CR LF counts as one.
    public func previousCaret(before offset: Int) -> Int {
        TextWindow(tree: tree, around: offset, radius: 64).previousGrapheme(beforeByte: offset)
    }

    public func nextCaret(after offset: Int) -> Int {
        TextWindow(tree: tree, around: offset, radius: 64).nextGrapheme(afterByte: offset)
    }
}
