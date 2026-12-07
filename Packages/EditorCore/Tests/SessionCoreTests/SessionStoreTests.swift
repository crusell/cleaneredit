import EditorCore
import Foundation
import Testing
@testable import SessionCore

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("session-tests-\(UUID().uuidString)", isDirectory: true)
}

private func text(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "<missing>" }

/// Writes a snapshot and returns a record referencing it.
private func record(_ store: SessionStore, id: String, rev: UInt64, _ s: String, sel: Int = 0) throws -> TabRecord {
    let name = SessionStore.snapshotName(tab: id, revision: rev)
    try store.writeSnapshot(PieceTree(Array(s.utf8)), name: name)
    return TabRecord(id: id, isDirty: true, snapshot: name, snapshotLength: s.utf8.count, selectionAnchor: sel, selectionHead: sel)
}

@Suite struct SessionStoreTests {
    @Test func roundTripsManifestAndSnapshots() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var clean = TabRecord(id: "clean", path: "/tmp/x.txt", bookmark: Data([1, 2, 3]), encoding: "windows1252",
                              scrollAnchor: 40, scrollY: 3.5, scrollX: 12)
        clean.fingerprint = FileFingerprint(size: 1, mtimeSec: 2, mtimeNsec: 3, sampleHash: 4)
        let m = SessionManifest(generation: 1, windowFrame: "{{1, 2}, {300, 400}}", activeTab: 1,
                                tabs: [clean, try record(store, id: "u", rev: 1, "héllo\n😀", sel: 3)])
        try store.commit(m)

        let reopened = try SessionStore(directory: dir)
        let loaded = try #require(reopened.load())
        #expect(!loaded.fromBackup)
        #expect(loaded.manifest == m)
        #expect(text(reopened.snapshotPath("u.1.txt")) == "héllo\n😀")
        #expect(reopened.orphans().isEmpty)
    }

    /// Launch reads the manifests early on a background thread; the load then uses them, and tidies as usual.
    @Test func loadUsesPrefetchedManifests() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")]))
        let g2 = SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "two")])
        try store.commit(g2)
        SessionStore.prefetch(directory: dir)
        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.manifest == g2)
        #expect(!loaded.fromBackup)
        #expect(!FileManager.default.fileExists(atPath: store.snapshotPath("a.1.txt")))   // superseded, from the backup
    }

    @Test func emptyDirectoryHasNoSession() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try SessionStore(directory: dir).load() == nil)
    }

    @Test func corruptManifestFallsBackToBackup() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let g1 = SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")])
        try store.commit(g1)
        let g2 = SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "one two")])
        try store.commit(g2)
        // Flip a byte in the manifest payload: the checksum no longer matches.
        var data = try Data(contentsOf: store.manifestURL)
        data[data.count / 2] ^= 0xFF
        try data.write(to: store.manifestURL)

        let reopened = try SessionStore(directory: dir)
        let loaded = try #require(reopened.load())
        #expect(loaded.fromBackup)
        #expect(loaded.manifest.generation == 1)
        #expect(text(reopened.snapshotPath("a.1.txt")) == "one")
        // The newer text is not lost: it is offered through Recover….
        #expect(reopened.orphans().map(\.lastPathComponent) == ["a.2.txt"])
    }

    @Test func manifestWithMissingSnapshotFallsBackToBackup() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")]))
        try store.commit(SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "two")]))
        unlink(store.snapshotPath("a.2.txt"))
        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.fromBackup)
        #expect(loaded.manifest.generation == 1)
    }

    @Test func truncatedSnapshotFailsTheLengthCheck() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")]))
        try store.commit(SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "two three")]))
        truncate(store.snapshotPath("a.2.txt"), 2)
        #expect(try SessionStore(directory: dir).load()?.manifest.generation == 1)
    }

    /// A crash after a snapshot was written but before its manifest: the snapshot is an orphan, the session is the
    /// last committed one, and the leftover temp files are removed.
    @Test func uncommittedSnapshotBecomesOrphan() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")]))
        _ = try record(store, id: "a", rev: 2, "one two")
        try Data("partial".utf8).write(to: store.buffers.appendingPathComponent("a.3.txt.tmp"))
        try Data("partial".utf8).write(to: dir.appendingPathComponent("session.plist.tmp"))

        let reopened = try SessionStore(directory: dir)
        let loaded = try #require(reopened.load())
        #expect(loaded.manifest.generation == 1)
        #expect(reopened.orphans().map(\.lastPathComponent) == ["a.2.txt"])
        #expect(text(reopened.orphans()[0].path) == "one two")
        #expect(!FileManager.default.fileExists(atPath: reopened.buffers.appendingPathComponent("a.3.txt.tmp").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.plist.tmp").path))
    }

    /// Two crashes in a row can leave orphans with the same name (generations restart from the last commit):
    /// the earlier one is kept.
    @Test func orphanWithTheSameNameIsNotOverwritten() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "one")]))
        _ = try record(store, id: "a", rev: 2, "first crash")
        _ = try SessionStore(directory: dir).load()
        _ = try record(store, id: "a", rev: 2, "second crash")
        let reopened = try SessionStore(directory: dir)
        _ = reopened.load()
        #expect(Set(reopened.orphans().map { text($0.path) }) == ["first crash", "second crash"])
    }

    @Test func commitDeletesSnapshotsNoGenerationReferences() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "1")]))
        try store.commit(SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "2")]))
        // Generation 1 is the backup now, so its snapshot stays.
        #expect(FileManager.default.fileExists(atPath: store.snapshotPath("a.1.txt")))
        try store.commit(SessionManifest(generation: 3, tabs: [try record(store, id: "a", rev: 3, "3")]))
        #expect(!FileManager.default.fileExists(atPath: store.snapshotPath("a.1.txt")))
        #expect(FileManager.default.fileExists(atPath: store.snapshotPath("a.2.txt")))
        // A clean session (no snapshots) still keeps the backup's until the next generation.
        try store.commit(SessionManifest(generation: 4))
        try store.commit(SessionManifest(generation: 5))
        let left = try FileManager.default.contentsOfDirectory(atPath: store.buffers.path).filter { $0.hasSuffix(".txt") }
        #expect(left.isEmpty)
    }

    /// Loading a current manifest deletes the backup's superseded snapshots instead of orphaning them.
    @Test func supersededSnapshotsAreNotOrphans() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        try store.commit(SessionManifest(generation: 1, tabs: [try record(store, id: "a", rev: 1, "1")]))
        try store.commit(SessionManifest(generation: 2, tabs: [try record(store, id: "a", rev: 2, "2")]))
        let reopened = try SessionStore(directory: dir)
        #expect(reopened.load()?.manifest.generation == 2)
        #expect(reopened.orphans().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reopened.snapshotPath("a.1.txt")))
    }

    @Test func orphansExpireAfterSevenDays() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        _ = try record(store, id: "old", rev: 1, "old")
        let now = Date()
        _ = store.load(now: now.addingTimeInterval(-8 * 24 * 3600))
        #expect(store.orphans().count == 1)
        _ = try record(store, id: "new", rev: 1, "new")
        _ = store.load(now: now)
        #expect(store.orphans().map(\.lastPathComponent) == ["new.1.txt"])
        store.removeOrphans(store.orphans())
        #expect(store.orphans().isEmpty)
    }

    @Test func otherSchemaIsRejected() throws {
        let env: [String: Any] = ["schema": 99, "checksum": "0", "payload": Data()]
        let data = try PropertyListSerialization.data(fromPropertyList: env, format: .binary, options: 0)
        #expect(SessionStore.decode(data) == nil)
        #expect(SessionStore.decode(Data("garbage".utf8)) == nil)
    }
}

@Suite struct FingerprintTests {
    @Test func changesWithContentAndMtime() throws {
        let dir = tempDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("f.txt").path
        let big = [UInt8](repeating: 0x61, count: 100_000)
        try Data(big).write(to: URL(fileURLWithPath: path))
        let a = try #require(FileFingerprint(path: path))
        #expect(a.size == 100_000)
        #expect(FileFingerprint(path: path) == a)

        // Same size, a byte changed in the middle sample, mtime restored: the sampled hash still differs.
        var changed = big
        changed[50_000] = 0x62
        try Data(changed).write(to: URL(fileURLWithPath: path))
        var times = [timespec(tv_sec: Int(a.mtimeSec), tv_nsec: Int(a.mtimeNsec)), timespec(tv_sec: Int(a.mtimeSec), tv_nsec: Int(a.mtimeNsec))]
        utimensat(AT_FDCWD, path, &times, 0)
        let b = try #require(FileFingerprint(path: path))
        #expect(b.mtimeSec == a.mtimeSec && b.mtimeNsec == a.mtimeNsec)
        #expect(b != a)
        #expect(FileFingerprint(path: path + ".missing") == nil)
    }

    @Test func fnvMatchesReferenceValues() {
        #expect(FNV1a.hash([UInt8]()) == 0xcbf2_9ce4_8422_2325)
        #expect(FNV1a.hash(Array("a".utf8)) == 0xaf63_dc4c_8601_ec8c)
    }
}
