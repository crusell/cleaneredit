import Darwin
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

    @Test func markUnsavedMakesTheBufferDirtyUntilSaved() {
        let b = EditBuffer(tree: PieceTree(Array("restored".utf8)))
        #expect(!b.isDirty)
        b.markUnsaved()
        #expect(b.isDirty)
        b.markSaved()
        #expect(!b.isDirty)
    }

    /// Hot-exit snapshots load byte for byte: a leading BOM-like sequence and CRLF stay, nothing is detected.
    @Test func snapshotLoadsBytesUnchanged() throws {
        let path = tempPath("snapshot.txt")
        defer { unlink(path) }
        let bytes: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("a\r\nb\r\n".utf8)
        writeFile(path, bytes)
        let loaded = try DocumentIO.loadSnapshot(path: path)
        #expect(loaded.tree.copyBytes(0..<loaded.tree.byteCount) == bytes)
        #expect(loaded.encoding == .utf8)
        #expect(loaded.lineEndings.crlf == 2)
    }
}
