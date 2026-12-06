import EditorCore
import Foundation
import Testing
@testable import SessionCore

/// Large-tier session storage (PLAN 5 Two tiers): original + append-only add buffer + piece list.
@Suite struct JournalTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-tests-\(UUID().uuidString)")

    func lines(_ n: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0x6C, count: n)
        for i in stride(from: 99, to: n, by: 100) { b[i] = 10 }
        return b
    }

    func bytes(_ t: PieceTree) -> [UInt8] { t.copyBytes(0..<t.byteCount) }

    @Test func pieceListRoundTripsAndRejectsDamage() {
        let spans = [PieceSpan(source: .original, offset: 0, length: 1 << 30),
                     PieceSpan(source: .add, offset: 7, length: 12),
                     PieceSpan(source: .original, offset: (1 << 30) + 5, length: 99)]
        let data = PieceList.encode(spans, addLength: 19)
        #expect(data.count == 21 + 3 * 17 + 8)
        let decoded = PieceList.decode(data)
        #expect(decoded?.spans == spans && decoded?.addLength == 19)
        var bad = data
        bad[30] ^= 1
        #expect(PieceList.decode(bad) == nil)
        #expect(PieceList.decode(Array(data.dropLast())) == nil)
        #expect(PieceList.decode([]) == nil)
    }

    /// A large file opened from a clone, edited with a file-backed add buffer: commit, reopen, restore.
    @Test func journalOfAMappedOriginalRestores() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let size = ByteSource.smallFileLimit + 12_345
        try Data(lines(size)).write(to: store.buffers.appendingPathComponent("c1.orig"))
        let original = try ByteSource(path: store.snapshotPath("c1.orig"))
        let add = try AddBuffer(path: store.snapshotPath("c1.add"))
        var tree = PieceTree(original: original, add: add)
        tree = tree.inserting(Array("inserted\n".utf8), at: 5_000_000).deleting(10..<20_000)
        tree = tree.inserting(Array("é end".utf8), at: tree.byteCount)

        let journal = try write(store, tree, tab: "t", rev: 1, original: "c1.orig", add: "c1.add")
        try store.commit(SessionManifest(generation: 1, tabs: [TabRecord(id: "t", isDirty: true, journal: journal)]))
        // Bytes appended after the commit (a crash before the next manifest) are ignored on restore.
        let more = tree.inserting(Array("not committed".utf8), at: 0)
        #expect(add.count > journal.addLength && more.byteCount > tree.byteCount)

        let reopened = try SessionStore(directory: dir)
        let m = try #require(reopened.load()).manifest
        #expect(m.tabs[0].journal == journal)
        let (restored, pending) = try reopened.restoreJournal(journal)
        #expect(pending === restored.original)
        #expect(bytes(restored) == bytes(tree))
        // Typing continues after the valid length, overwriting the uncommitted bytes.
        let typed = restored.inserting(Array("x".utf8), at: 3)
        #expect(restored.add.count == journal.addLength + 1)
        #expect(typed.copyBytes(0..<10) == Array(bytes(tree)[0..<3]) + Array("x".utf8) + Array(bytes(tree)[3..<9]))
    }

    /// A large Untitled buffer (a big paste): empty original, in-memory add buffer written as deltas.
    @Test func journalOfAnUntitledBufferWritesOnlyNewBytes() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var tree = PieceTree([UInt8]())
        tree = tree.inserting(lines(ByteSource.smallFileLimit + 10), at: 0)
        try store.writeAdd(tree.add, range: 0..<tree.add.count, name: "u.add")
        let first = JournalRecord(original: nil, originalLength: 0, add: "u.add", addLength: tree.add.count,
                                  pieces: SessionStore.piecesName(tab: "u", revision: 1), length: tree.byteCount)
        try store.writePieces(tree.spans(), addLength: first.addLength, name: first.pieces)
        try store.commit(SessionManifest(generation: 1, tabs: [TabRecord(id: "u", isDirty: true, journal: first)]))

        let written = tree.add.count
        tree = tree.inserting(Array("more\n".utf8), at: 100).deleting(0..<3)
        try store.writeAdd(tree.add, range: written..<tree.add.count, name: "u.add")
        let second = JournalRecord(original: nil, originalLength: 0, add: "u.add", addLength: tree.add.count,
                                   pieces: SessionStore.piecesName(tab: "u", revision: 2), length: tree.byteCount)
        try store.writePieces(tree.spans(), addLength: second.addLength, name: second.pieces)
        try store.commit(SessionManifest(generation: 2, tabs: [TabRecord(id: "u", isDirty: true, journal: second)]))

        let reopened = try SessionStore(directory: dir)
        let m = try #require(reopened.load()).manifest
        let (restored, pending) = try reopened.restoreJournal(try #require(m.tabs[0].journal))
        #expect(pending == nil && restored.newlinesKnown)
        #expect(bytes(restored) == bytes(tree))
        #expect(restored.newlineCount == tree.newlineCount)
        #expect(restored.add.path == reopened.snapshotPath("u.add"))      // file-backed from now on
    }

    /// A small in-memory original is written once; a large document over it restores.
    @Test func smallOriginalIsWrittenOnce() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var tree = PieceTree(Array("small original\nfile\n".utf8))
        tree = tree.inserting(lines(ByteSource.smallFileLimit), at: 6)
        try store.writeOriginal(tree.original, name: "s.1.orig")
        try store.writeAdd(tree.add, range: 0..<tree.add.count, name: "s.add")
        let j = try write(store, tree, tab: "s", rev: 1, original: "s.1.orig", add: "s.add", writeAdd: false)
        let (restored, pending) = try store.restoreJournal(j)
        #expect(pending == nil)
        #expect(bytes(restored) == bytes(tree))
    }

    @Test func missingOrShortJournalFilesFallBackToBackup() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var tree = PieceTree([UInt8]()).inserting(lines(1000), at: 0)
        try store.writeAdd(tree.add, range: 0..<tree.add.count, name: "a.add")
        let j1 = try write(store, tree, tab: "a", rev: 1, original: nil, add: "a.add", writeAdd: false)
        try store.commit(SessionManifest(generation: 1, tabs: [TabRecord(id: "a", isDirty: true, journal: j1)]))
        let written = tree.add.count
        tree = tree.inserting(Array("second".utf8), at: 0)
        try store.writeAdd(tree.add, range: written..<tree.add.count, name: "a.add")
        let j2 = try write(store, tree, tab: "a", rev: 2, original: nil, add: "a.add", writeAdd: false)
        try store.commit(SessionManifest(generation: 2, tabs: [TabRecord(id: "a", isDirty: true, journal: j2)]))
        // The add file lost its tail (say, a disk error): generation 2 is incomplete, generation 1 is not.
        #expect(truncate(store.snapshotPath("a.add"), off_t(written)) == 0)
        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.fromBackup && loaded.manifest.generation == 1)
        // The pieces file of generation 2 is gone with it: piece lists no generation needs are deleted.
        #expect(!FileManager.default.fileExists(atPath: store.snapshotPath(j2.pieces)))
    }

    @Test func unreferencedLargeFilesAreDeletedAtLoadAndRetiredOnesAfterCommit() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var tree = PieceTree([UInt8]()).inserting(lines(500), at: 0)
        try store.writeAdd(tree.add, range: 0..<tree.add.count, name: "keep.add")
        let j = try write(store, tree, tab: "k", rev: 1, original: nil, add: "keep.add", writeAdd: false)
        for name in ["stale.orig", "stale.add", "stale.utf8", "x.9.pieces", "retire.orig"] {
            FileManager.default.createFile(atPath: store.snapshotPath(name), contents: Data([1]))
        }
        try store.commit(SessionManifest(generation: 1, tabs: [TabRecord(id: "k", isDirty: true, journal: j)]))
        #expect(!FileManager.default.fileExists(atPath: store.snapshotPath("x.9.pieces")))   // unreferenced piece list

        // Retiring a referenced file keeps it; an unreferenced one is deleted.
        let deleted = try store.commit(SessionManifest(generation: 2, tabs: [TabRecord(id: "k", isDirty: true, journal: j)]),
                                       retiring: ["keep.add", "retire.orig"])
        #expect(deleted == ["retire.orig"])
        #expect(FileManager.default.fileExists(atPath: store.snapshotPath("keep.add")))

        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.manifest.tabs[0].journal == j)
        for name in ["stale.orig", "stale.add", "stale.utf8"] {
            #expect(!FileManager.default.fileExists(atPath: store.snapshotPath(name)))
        }
        for name in j.files { #expect(FileManager.default.fileExists(atPath: store.snapshotPath(name))) }
    }

    /// Writes the piece list (and, unless already written, the whole add buffer) and returns the record.
    func write(_ store: SessionStore, _ tree: PieceTree, tab: String, rev: UInt64, original: String?, add: String,
               writeAdd: Bool = true) throws -> JournalRecord {
        if writeAdd {
            if tree.add.path == nil { try store.writeAdd(tree.add, range: 0..<tree.add.count, name: add) } else { #expect(tree.add.sync()) }
        }
        let j = JournalRecord(original: original, originalLength: tree.original.count, add: add, addLength: tree.add.count,
                              pieces: SessionStore.piecesName(tab: tab, revision: rev), length: tree.byteCount)
        try store.writePieces(tree.spans(), addLength: j.addLength, name: j.pieces)
        return j
    }
}
