import EditorCore
import Foundation
import Testing
@testable import SessionCore

/// Phase 8 (PLAN 3.13): every window in the session manifest, the schema 1 upgrade, window placement on restore.
@Suite struct SessionWindowsTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("session-windows-\(UUID().uuidString)", isDirectory: true)
    }

    private func record(_ store: SessionStore, id: String, rev: UInt64, _ s: String) throws -> TabRecord {
        let name = SessionStore.snapshotName(tab: id, revision: rev)
        try store.writeSnapshot(PieceTree(Array(s.utf8)), name: name)
        return TabRecord(id: id, isDirty: true, snapshot: name, snapshotLength: s.utf8.count)
    }

    @Test func roundTripsEveryWindow() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let screen = ScreenRecord(displayID: 7, frame: "{{0, 0}, {1440, 875}}")
        let windows = [
            WindowRecord(frame: "{{10, 20}, {800, 600}}", screen: screen, activeTab: 1,
                         tabs: [TabRecord(id: "a", path: "/f/a.txt"), try record(store, id: "u1", rev: 1, "one")],
                         folderPath: "/f", folderBookmark: Data([1]), sidebarWidth: 200, sidebarHidden: false),
            WindowRecord(frame: "{{50, 60}, {700, 500}}", screen: screen, isFullScreen: true, activeTab: 0,
                         tabs: [try record(store, id: "u2", rev: 1, "two")], folderPath: "/g", folderBookmark: Data([2])),
            WindowRecord(frame: "{{90, 100}, {600, 400}}", activeTab: 0, tabs: [try record(store, id: "u3", rev: 1, "three")]),
        ]
        let m = SessionManifest(generation: 1, windows: windows)
        try store.commit(m)

        let reopened = try SessionStore(directory: dir)
        let loaded = try #require(reopened.load())
        #expect(!loaded.fromBackup)
        #expect(loaded.manifest == m)
        #expect(loaded.manifest.tabs.map(\.id) == ["a", "u1", "u2", "u3"])
        // Snapshots of every window are referenced: none became an orphan.
        #expect(reopened.orphans().isEmpty)
        #expect(m.referencedFiles == ["u1.1.txt", "u2.1.txt", "u3.1.txt"])
    }

    @Test func missingSnapshotInAnyWindowFallsBackToBackup() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let g1 = SessionManifest(generation: 1, windows: [WindowRecord(tabs: [try record(store, id: "a", rev: 1, "x")]),
                                                         WindowRecord(tabs: [try record(store, id: "b", rev: 1, "y")])])
        try store.commit(g1)
        let g2 = SessionManifest(generation: 2, windows: [WindowRecord(tabs: [try record(store, id: "a", rev: 1, "x")]),
                                                         WindowRecord(tabs: [try record(store, id: "b", rev: 2, "yy")])])
        try store.commit(g2)
        try FileManager.default.removeItem(atPath: store.snapshotPath("b.2.txt"))
        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.fromBackup)
        #expect(loaded.manifest == g1)
    }

    @Test func schema1ManifestIsReadAsOneWindow() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let tab = try record(store, id: "old", rev: 3, "from phase 7")
        let v1 = SessionManifestV1(generation: 3, windowFrame: "{{1, 2}, {300, 400}}", activeTab: 0, tabs: [tab],
                                   folderPath: "/p", folderBookmark: Data([9]), sidebarWidth: 180, sidebarHidden: true)
        try SessionStore.encodeV1(v1).write(to: store.manifestURL)

        let loaded = try #require(try SessionStore(directory: dir).load())
        #expect(loaded.manifest.generation == 3)
        #expect(loaded.manifest.windows == [WindowRecord(frame: "{{1, 2}, {300, 400}}", activeTab: 0, tabs: [tab],
                                                         folderPath: "/p", folderBookmark: Data([9]), sidebarWidth: 180,
                                                         sidebarHidden: true)])
        #expect(store.orphans().isEmpty)
        // The next commit is schema 2 and reads back the same.
        let next = try SessionStore(directory: dir)
        _ = next.load()
        try next.commit(SessionManifest(generation: 4, windows: loaded.manifest.windows))
        #expect(try SessionStore(directory: dir).load()?.manifest.windows == loaded.manifest.windows)
    }

    @Test func placementKeepsWindowOnItsScreen() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let side = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let saved = ScreenRecord(displayID: 2, frame: NSStringFromRect(side))
        let w = CGRect(x: 1600, y: 100, width: 800, height: 600)
        // Same arrangement: unchanged.
        #expect(WindowPlacement.frame(w, on: saved, screens: [(1, main), (2, side)]) == w)
        // The external screen now sits left of the main one: the window follows it.
        let moved = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        #expect(WindowPlacement.frame(w, on: saved, screens: [(1, main), (2, moved)])
                == CGRect(x: -1760, y: 100, width: 800, height: 600))
        // The screen is gone and the frame is on no other screen: default placement.
        #expect(WindowPlacement.frame(w, on: saved, screens: [(1, main)]) == nil)
        // No screen recorded (schema 1): kept if it is on a screen.
        let onMain = CGRect(x: 100, y: 100, width: 400, height: 300)
        #expect(WindowPlacement.frame(onMain, on: nil, screens: [(1, main)]) == onMain)
        // Its screen got smaller: clamped onto it.
        let small = CGRect(x: 1440, y: 0, width: 1024, height: 700)
        #expect(WindowPlacement.frame(w, on: saved, screens: [(1, main), (2, small)])
                == CGRect(x: 1600, y: 100, width: 800, height: 600))
        let big = CGRect(x: 1440, y: 0, width: 1920, height: 1055)
        let wide = CGRect(x: 2000, y: 0, width: 1500, height: 1000)
        #expect(WindowPlacement.frame(wide, on: ScreenRecord(displayID: 2, frame: NSStringFromRect(big)),
                                      screens: [(2, small)]) == CGRect(x: 1440, y: 0, width: 1024, height: 700))
        #expect(WindowPlacement.frame(.zero, on: nil, screens: [(1, main)]) == nil)
    }
}
