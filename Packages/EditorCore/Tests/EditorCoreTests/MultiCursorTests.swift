import Testing
@testable import EditorCore

@Suite struct MultiCursorTests {
    func text(_ b: EditBuffer) -> String { String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) }
    func carets(_ b: EditBuffer) -> [Int] { b.selections.all.map(\.head) }

    func buffer(_ s: String, carets: [Int]) -> EditBuffer {
        let b = EditBuffer(tree: PieceTree(Array(s.utf8)))
        b.setSelections(carets.map { Selection(caret: $0) }, primary: 0)
        return b
    }

    @Test func selectionSetSortsAndMerges() {
        let s = SelectionSet([Selection(anchor: 5, head: 8), Selection(caret: 2), Selection(caret: 2), Selection(anchor: 7, head: 10),
                              Selection(caret: 10)], primary: 3)
        #expect(s.all == [Selection(caret: 2), Selection(anchor: 5, head: 10), Selection(caret: 10)])
        #expect(s.primary == 1)                          // the merged selection that contains the primary
        #expect(s.indices(touching: 9..<20) == 1..<3)
        #expect(s.indices(touching: 0..<1) == 0..<0)
    }

    @Test func editMapShiftsOffsets() {
        let m = EditMap(ranges: [2..<4, 6..<6, 9..<12], lengths: [1, 3, 0])
        #expect(m.map(0) == 0)
        #expect(m.map(2) == 2)
        #expect(m.map(3) == 3)            // inside the first edit: end of its replacement
        #expect(m.map(4) == 3)
        #expect(m.map(6) == 5)            // an insertion point stays before the inserted text
        #expect(m.map(7) == 9)
        #expect(m.map(13) == 12)
        #expect(m.newStart(2) == 11)
    }

    @Test func typingAtSeveralCursorsIsOneUndoStep() {
        let b = buffer("a\nb\nc", carets: [0, 2, 4])
        b.insert("x")
        b.insert("y")
        #expect(text(b) == "xya\nxyb\nxyc")
        #expect(carets(b) == [2, 6, 10])
        #expect(b.undoStack.count == 1)
        b.undo()
        #expect(text(b) == "a\nb\nc")
        #expect(carets(b) == [0, 2, 4])
        b.redo()
        #expect(text(b) == "xya\nxyb\nxyc")
    }

    @Test func deleteBackwardAtCursorsMergesAtStart() {
        let b = buffer("abc", carets: [0, 1, 2])
        b.deleteBackward()
        #expect(text(b) == "c")
        #expect(carets(b) == [0])
        b.undo()
        #expect(text(b) == "abc")
    }

    @Test func selectionsAndCaretsDeleteTogether() {
        let b = EditBuffer(tree: PieceTree(Array("hello world".utf8)))
        b.setSelections([Selection(anchor: 0, head: 5), Selection(caret: 11)], primary: 1)
        b.deleteBackward()
        #expect(text(b) == " worl")
        #expect(carets(b) == [0, 5])
        #expect(b.selections.primary == 1)
        #expect(b.undoName == "Delete")
    }

    @Test func movesApplyToEveryCursorAndMerge() {
        let b = buffer("abcdef", carets: [1, 2, 5])
        b.moveLeft()
        #expect(carets(b) == [0, 1, 4])
        b.moveLeft()
        #expect(carets(b) == [0, 3])                    // two carets met at 0
        b.moveRight(extend: true)
        #expect(b.selections.all == [Selection(anchor: 0, head: 1), Selection(anchor: 3, head: 4)])
        b.setCaret(2)
        #expect(!b.hasMultipleSelections)
    }

    @Test func pasteOneTextPerCursor() {
        let b = buffer("a\nb\n", carets: [1, 3])
        b.replaceSelections(withEach: [Array("1".utf8), Array("22".utf8)])
        #expect(text(b) == "a1\nb22\n")
        #expect(carets(b) == [2, 6])
    }

    @Test func inputMethodCommitIsMirrored() {
        let b = buffer("ab", carets: [1, 2])
        b.setSelections([Selection(caret: 1), Selection(caret: 2)], primary: 1)
        // Marked text at the primary only, other cursors keep their place.
        b.replacePrimary(2..<2, with: Array("か".utf8), selectionAfter: Selection(caret: 5))
        #expect(text(b) == "abか")
        #expect(carets(b) == [1, 5])
        // Commit replaces the marked text and inserts the same text at the other cursors.
        b.replaceMirrored(primary: 2..<5, others: { $0.range }, with: Array("漢".utf8))
        #expect(text(b) == "a漢b漢")
        #expect(carets(b) == [4, 8])
        #expect(b.selections.primary == 1)
    }

    /// Many cursors take the one-pass rebuild; typed runs coalesce into one piece per cursor.
    @Test func thousandCursorsMatchNaiveEditsAndStayCompact() {
        let line = "line of text\n"
        let source = String(repeating: line, count: 1000)
        let lineLen = line.utf8.count
        let b = buffer(source, carets: (0..<1000).map { $0 * lineLen })
        let piecesBefore = b.tree.pieceCount
        for ch in ["a", "b", "c", "d"] { b.insert(ch) }
        #expect(text(b) == String(repeating: "abcd" + line, count: 1000))
        #expect(b.tree.pieceCount <= piecesBefore + 2 * 1000 + 2)
        #expect(b.undoStack.count == 1)
        b.deleteBackward()
        #expect(text(b) == String(repeating: "abc" + line, count: 1000))
        #expect(b.tree.newlineCount == 1000)
        b.undo(); b.undo()
        #expect(text(b) == source)
    }

    @Test func bulkReplaceMatchesSequential() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<30 {
            var bytes = (0..<Int.random(in: 0...3000, using: &rng)).map { _ in Array("ab\nc".utf8).randomElement(using: &rng)! }
            var t = PieceTree(bytes)
            // Fragment the tree first.
            for _ in 0..<20 {
                let at = Int.random(in: 0...bytes.count, using: &rng)
                t = t.inserting(Array("Q\n".utf8), at: at)
                bytes.insert(contentsOf: Array("Q\n".utf8), at: at)
            }
            var cuts = (0..<Int.random(in: 0...60, using: &rng)).map { _ in Int.random(in: 0...bytes.count, using: &rng) }.sorted()
            if cuts.count % 2 == 1 { cuts.removeLast() }
            var ranges: [Range<Int>] = [], slices: [Range<Int>] = [], arena: [UInt8] = []
            for k in stride(from: 0, to: cuts.count, by: 2) {
                ranges.append(cuts[k]..<cuts[k + 1])
                let rep = Array(String(repeating: "z\n", count: Int.random(in: 0...2, using: &rng)).utf8)
                slices.append(arena.count..<(arena.count + rep.count))
                arena += rep
            }
            let got = t.replacing(ranges, arena: arena, slices: slices)
            var expected = bytes
            for i in ranges.indices.reversed() { expected.replaceSubrange(ranges[i], with: arena[slices[i]]) }
            #expect(got.copyBytes(0..<got.byteCount) == expected)
            #expect(got.newlineCount == expected.filter { $0 == 10 }.count)
            _ = got.checkInvariants()
        }
    }
}
