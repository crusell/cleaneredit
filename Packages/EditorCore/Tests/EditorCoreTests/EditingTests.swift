import Testing
@testable import EditorCore

@Suite struct EditingTests {
    func text(_ b: EditBuffer) -> String { String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) }

    @Test func typingAndDeleting() {
        let b = EditBuffer(tree: PieceTree(Array("ac".utf8)))
        b.setCaret(1)
        b.insert("b")
        #expect(text(b) == "abc" && b.selection == Selection(caret: 2))
        b.deleteBackward()
        #expect(text(b) == "ac" && b.selection.head == 1)
        b.deleteForward()
        #expect(text(b) == "a")
        #expect(b.version == 3)
    }

    @Test func graphemeAwareMovesAndDeletes() {
        let s = "x👍🏽e\u{301}\r\ny"
        let b = EditBuffer(tree: PieceTree(Array(s.utf8)))
        b.setCaret(1)
        b.moveRight()
        #expect(b.selection.head == 1 + Array("👍🏽".utf8).count)
        b.moveRight()
        let afterE = b.selection.head
        #expect(afterE == 1 + Array("👍🏽e\u{301}".utf8).count)
        b.moveRight()
        #expect(b.selection.head == afterE + 2)          // CR LF is one stop
        b.deleteBackward()
        #expect(text(b) == "x👍🏽e\u{301}y")
        b.setCaret(1 + Array("👍🏽".utf8).count)
        b.deleteBackward()
        #expect(text(b) == "xe\u{301}y")
    }

    @Test func selectionReplaceAndCollapse() {
        let b = EditBuffer(tree: PieceTree(Array("hello world".utf8)))
        b.move(to: 0, extend: false)
        for _ in 0..<5 { b.moveRight(extend: true) }
        #expect(b.selection.range == 0..<5)
        b.insert("bye")
        #expect(text(b) == "bye world" && b.selection == Selection(caret: 3))
        b.move(to: 9, extend: true)
        b.moveLeft()
        #expect(b.selection == Selection(caret: 3))
    }

    @Test func boundaries() {
        let b = EditBuffer(tree: PieceTree([UInt8]()))
        b.deleteBackward(); b.deleteForward(); b.moveLeft(); b.moveRight()
        #expect(b.tree.byteCount == 0 && b.version == 0)
    }
}
