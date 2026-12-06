import EditorCore
import Foundation

/// An open buffer: piece tree over the (cloned) original plus the edit state. No NSDocument (PLAN 3.10).
@MainActor
final class Document {
    let url: URL?
    let buffer: EditBuffer
    /// Path of the APFS clone in the container, when the original was large enough to map.
    private(set) var clonePath: String?
    /// Called after text or line-index changes.
    var onChange: (() -> Void)?
    private(set) var lineIndexMs: Double?
    /// Time spent in `init(url:)` (clone + map + tree), for measurements.
    private(set) var openMs: Double = 0

    var displayName: String { url?.lastPathComponent ?? "Untitled" }
    var tree: PieceTree { buffer.tree }

    init() {
        url = nil
        buffer = EditBuffer(tree: PieceTree([UInt8]()))
    }

    /// Opens `url`. Large files are cloned into the container and the clone is mapped (PLAN 3.2); if cloning
    /// fails (other volume, network share) the original is mapped directly. The line index runs in the background.
    init(url: URL) throws {
        self.url = url
        let start = Perf.now()
        // Resolved so a symlink's size is its target's and the clone is of the target, not of the link.
        let path = url.resolvingSymlinksInPath().path
        let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        var mapPath = path
        var clone: String?
        if size >= ByteSource.smallFileLimit, let dir = Document.buffersDirectory() {
            let dst = dir.appendingPathComponent(UUID().uuidString + ".orig").path
            do {
                try FileClone.clone(path, to: dst)
                mapPath = dst
                clone = dst
            } catch {
                Perf.log.info("clone failed (\(error.code)), mapping original")
            }
        }
        clonePath = clone
        let source: ByteSource
        do {
            source = try ByteSource(path: mapPath)
        } catch {
            if let clone { try? FileManager.default.removeItem(atPath: clone) }
            throw error
        }
        if source.isMapped {
            buffer = EditBuffer(tree: PieceTree(original: source))
            startLineIndex(source)
        } else {
            buffer = EditBuffer(tree: PieceTree(indexing: source))
        }
        openMs = Perf.ms(Perf.now() - start)
    }

    // Clones are removed by `Document.cleanUpBuffers()` at the next launch; per-buffer cleanup belongs
    // to hot exit (Phase 2), which decides which clones a session still needs.

    /// Index in the background; apply to the snapshot it started from if no edit happened meanwhile.
    private func startLineIndex(_ source: ByteSource) {
        let start = Perf.now()
        let snapshot = buffer.tree
        Task.detached(priority: .utility) {
            let counts = await LineIndex.build(source)
            let indexed = snapshot.withNewlineCounts(counts)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.buffer.tree.isIdentical(to: snapshot) {
                    self.buffer.replaceTreeKeepingText(indexed)
                } else {
                    self.buffer.replaceTreeKeepingText(self.buffer.tree.withNewlineCounts(counts))
                }
                self.lineIndexMs = Perf.ms(Perf.now() - start)
                malloc_zone_pressure_relief(nil, 0)   // return the index workers' buffers
                self.onChange?()
            }
        }
    }

    static func buffersDirectory() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = support.appendingPathComponent("CleanerEdit/buffers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// No session restore yet (Phase 2), so clones left from a previous run are unreferenced.
    static func cleanUpBuffers() {
        guard let dir = buffersDirectory(),
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for item in items where item.pathExtension == "orig" { try? FileManager.default.removeItem(at: item) }
    }
}
