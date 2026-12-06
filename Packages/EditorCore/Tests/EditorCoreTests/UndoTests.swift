import Testing
@testable import EditorCore

@Suite struct UndoTests {
    func text(_ b: EditBuffer) -> String { String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) }

    @Test func typingCoalescesUntilTheCaretMoves() {
        let b = EditBuffer(tree: PieceTree(Array("x".utf8)))
        b.setCaret(1)
        for c in "abc" { b.insert(String(c)) }
        #expect(b.undoStack.count == 1 && b.undoName == "Typing")
        b.moveLeft()
        b.insert("Z")
        #expect(text(b) == "xabZc" && b.undoStack.count == 2)
        b.undo()
        #expect(text(b) == "xabc" && b.selection == Selection(caret: 3))
        b.undo()
        #expect(text(b) == "x" && b.selection == Selection(caret: 1))
        #expect(!b.undo())
        b.redo()
        #expect(text(b) == "xabc" && b.selection == Selection(caret: 4))
        b.redo()
        #expect(text(b) == "xabZc" && !b.canRedo)
    }

    @Test func newlineEndsATypingRun() {
        let b = EditBuffer(tree: PieceTree([UInt8]()))
        b.insert("a"); b.insert("\n"); b.insert("b")
        #expect(b.undoStack.count == 2)
        b.undo()
        #expect(text(b) == "a\n")
    }

    @Test func deletesCoalesceByKind() {
        let b = EditBuffer(tree: PieceTree(Array("abcdef".utf8)))
        b.setCaret(4)
        b.deleteBackward(); b.deleteBackward()
        b.deleteForward(); b.deleteForward()
        #expect(text(b) == "ab" && b.undoStack.count == 2 && b.undoName == "Delete")
        b.undo()
        #expect(text(b) == "abef")
        b.undo()
        #expect(text(b) == "abcdef" && b.selection == Selection(caret: 4))
    }

    @Test func newEditClearsRedo() {
        let b = EditBuffer(tree: PieceTree([UInt8]()))
        b.insert("a")
        b.undo()
        #expect(b.canRedo)
        b.replace(0..<0, with: Array("q".utf8), name: "Paste")
        #expect(!b.canRedo && b.undoName == "Paste")
    }

    @Test func dirtyTracksTheSavedSnapshot() {
        let b = EditBuffer(tree: PieceTree(Array("abc".utf8)))
        #expect(!b.isDirty)
        b.setCaret(3)
        b.insert("d")
        #expect(b.isDirty)
        b.undo()
        #expect(!b.isDirty)
        b.redo()
        b.markSaved()
        #expect(!b.isDirty)
        b.undo()
        #expect(b.isDirty)
    }

    @Test func replaceAllIsOneUndoStep() {
        let b = EditBuffer(tree: PieceTree(Array("old text".utf8)))
        b.setCaret(8)
        b.replaceAll(with: PieceTree(Array("new".utf8)), name: "Reload")
        #expect(text(b) == "new" && b.selection == Selection(caret: 3) && b.undoName == "Reload")
        b.undo()
        #expect(text(b) == "old text")
    }

    @Test func lineIndexReachesEverySnapshot() {
        let src = ByteSource(bytes: Array("a\nb\nc\n".utf8))
        let b = EditBuffer(tree: PieceTree(original: src))
        #expect(!b.tree.newlinesKnown)
        b.insert("x")
        b.applyNewlineCounts(LineIndex.chunkCounts(src, range: 0..<LineIndex.chunkCount(src)), source: src)
        #expect(b.tree.newlinesKnown && b.tree.newlineCount == 3)
        #expect(b.undoStack.allSatisfy { $0.before.newlinesKnown && $0.after.newlinesKnown })
        #expect(b.isDirty)
        b.undo()
        #expect(!b.isDirty && b.tree.newlinesKnown)           // saved snapshot was mapped too, identity kept
    }

    @Test func imeCompositionIsOneStep() {
        let b = EditBuffer(tree: PieceTree([UInt8]()))
        b.replace(0..<0, with: Array("に".utf8), kind: .typing, selectionAfter: Selection(caret: 3))
        b.replace(0..<3, with: Array("にほ".utf8), kind: .typing, selectionAfter: Selection(caret: 6))
        b.replace(0..<6, with: Array("日本".utf8), kind: .typing)
        #expect(b.undoStack.count == 1)
        b.undo()
        #expect(b.tree.byteCount == 0)
    }
}

@Suite struct WordAndStatusTests {
    @Test func wordMoves() {
        let b = EditBuffer(tree: PieceTree(Array("foo bar.baz  e\u{301}t_1 日本".utf8)))
        #expect(b.wordEnd(after: 0) == 3)
        #expect(b.wordEnd(after: 3) == 7)
        #expect(b.wordEnd(after: 7) == 11)
        let et = 13
        #expect(b.wordEnd(after: 11) == et + Array("e\u{301}t_1".utf8).count)
        #expect(b.wordStart(before: 11) == 8)
        #expect(b.wordStart(before: 8) == 4)
        #expect(b.wordStart(before: 2) == 0)
        #expect(b.wordRange(at: 5) == 4..<7)
        #expect(b.wordRange(at: 7) == 7..<8)                  // the "." alone
        #expect(b.wordRange(at: 12) == 11..<13)               // the spaces
        #expect(b.wordEnd(after: b.tree.byteCount) == b.tree.byteCount)
    }

    @Test func lineAndColumn() {
        let b = EditBuffer(tree: PieceTree(Array("ab\ncé日x".utf8)))
        #expect(b.lineAndColumn(at: 0) == (1, 1))
        #expect(b.lineAndColumn(at: 2) == (1, 3))
        let x = 3 + Array("cé日".utf8).count
        #expect(b.lineAndColumn(at: x) == (2, 4))
        let unindexed = EditBuffer(tree: PieceTree(original: ByteSource(bytes: Array("a\nb".utf8))))
        #expect(unindexed.lineAndColumn(at: 3).line == nil)
        #expect(unindexed.lineAndColumn(at: 3).column == 2)
    }
}
