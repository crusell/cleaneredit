import Darwin
import Testing
@testable import EditorCore

/// Phase 3: truncation safety, file-backed add buffers, piece spans, counts after save, progress.
@Suite struct LargeFileTests {
    /// `count` bytes of 63-byte lines ("xxx…\n"), enough to be mapped.
    static func lines(_ count: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0x78, count: count)
        for i in stride(from: 63, to: count, by: 64) { b[i] = 10 }
        return b
    }

    /// A shared mapping faults on truncation on every file system, like a private one on ExFAT (measured; see
    /// `ByteSource.init(path:)`), so it stands in for those volumes here.
    @Test func truncatedMappedFileReadsZerosInsteadOfCrashing() throws {
        let path = tempPath("truncate.txt")
        defer { unlink(path) }
        let size = ByteSource.smallFileLimit + 3 * 65_536
        writeFile(path, Self.lines(size))
        let src = try ByteSource(path: path, shared: true)
        #expect(src.isMapped)
        let tree = PieceTree(original: src)
        #expect(tree.byte(at: 100) == 0x78)
        #expect(src.faultCount == 0)
        // Another writer truncates the file: the pages past the new end vanish from the mapping.
        #expect(truncate(path, 4096) == 0)
        #expect(tree.byte(at: size - 2) == 0)                 // SIGBUS without the guard
        #expect(countNewlines(src.bytes) == 4096 / 64)        // the whole mapping stays readable
        #expect(src.faultCount > 0)
        #expect(tree.byte(at: 100) == 0x78)                   // the surviving part still reads the file
    }

    /// On APFS a private mapping keeps the old bytes after truncation (no fault at all), which is what documents
    /// over clones and over uncloned APFS files rely on.
    @Test func privateMappingOnAPFSKeepsTheOldBytes() throws {
        let path = tempPath("private.txt")
        defer { unlink(path) }
        writeFile(path, Self.lines(ByteSource.smallFileLimit))
        let src = try ByteSource(path: path)
        #expect(truncate(path, 0) == 0)
        #expect(src.bytes[ByteSource.smallFileLimit - 2] == 0x78)
        #expect(src.faultCount == 0)
    }

    @Test func fileBackedAddBufferPersistsAndReopens() throws {
        let path = tempPath("add.bin")
        defer { unlink(path) }
        var expected: [UInt8] = []
        var pieces: [Piece] = []
        do {
            let add = try AddBuffer(path: path)
            #expect(add.path == path)
            // Crosses two 4 MB chunk boundaries.
            for k in 0..<140 {
                let bytes = [UInt8](repeating: UInt8(65 + k % 26), count: 65_000) + [10]
                pieces += bytes.withUnsafeBytes { add.append($0) }
                expected += bytes
            }
            #expect(add.count == expected.count)
            #expect(add.sync())
            var read: [UInt8] = []
            add.forEachRun(in: 0..<add.count) { read += $0 }
            #expect(read == expected)
        }
        #expect(pieces.allSatisfy { ($0.offset >> AddBuffer.chunkShift) == (($0.offset + $0.length - 1) >> AddBuffer.chunkShift) })
        // Reopen with the valid length: same bytes; appends continue after them, over anything left behind.
        let valid = expected.count - 1000
        let reopened = try AddBuffer(path: path, validLength: valid)
        #expect(reopened.count == valid)
        var read: [UInt8] = []
        reopened.forEachRun(in: 0..<valid) { read += $0 }
        #expect(read == Array(expected[0..<valid]))
        let more = Array("tail\n".utf8)
        let p = more.withUnsafeBytes { reopened.append($0) }
        #expect(p.first?.offset == valid)
        #expect(p.first?.newlines == 1)
        // Too short a file for the claimed length is an error, not a crash later.
        #expect(throws: SystemError.self) { try AddBuffer(path: path, validLength: 1 << 30) }
    }

    @Test func spansRoundTripAnEditedTree() throws {
        let path = tempPath("spans.txt"), addPath = tempPath("spans.add")
        defer { unlink(path); unlink(addPath) }
        let size = ByteSource.smallFileLimit + 100_000
        writeFile(path, Self.lines(size))
        let src = try ByteSource(path: path)
        let add = try AddBuffer(path: addPath)
        var tree = PieceTree(original: src, add: add)
        #expect(tree.spans() == [PieceSpan(source: .original, offset: 0, length: size)])
        tree = tree.inserting(Array("hello\nworld".utf8), at: 70_000)
        tree = tree.deleting(1_000_000..<1_500_123)
        tree = tree.inserting(Array("é\n".utf8), at: tree.byteCount)
        var caret = 3_000_000
        for k in 0..<50 {                           // typing: each insert continues the previous one
            let t = Array("t\(k)".utf8)
            tree = tree.inserting(t, at: caret)
            caret += t.count
        }
        let spans = tree.spans()
        // original | hello\nworld | original | (deleted) original | typing | original | é\n
        #expect(spans.count == 7)
        let rebuilt = try #require(PieceTree(original: src, add: add, spans: spans))
        #expect(rebuilt.byteCount == tree.byteCount)
        #expect(rebuilt.copyBytes(0..<rebuilt.byteCount) == tree.copyBytes(0..<tree.byteCount))
        #expect(!rebuilt.newlinesKnown)                  // mapped original: the line index fills counts in
        let counts = LineIndex.chunkCounts(src, range: 0..<LineIndex.chunkCount(src))
        let indexed = rebuilt.withNewlineCounts(counts)
        #expect(indexed.newlineCount == tree.withNewlineCounts(counts).newlineCount)
        #expect(indexed.checkInvariants() > 0)
        // A span past its source's end is rejected.
        #expect(PieceTree(original: src, add: add, spans: [PieceSpan(source: .add, offset: 0, length: add.count + 1)]) == nil)
    }

    @Test func spansOverEmptyOrInMemoryOriginalHaveCountsAtOnce() throws {
        let add = AddBuffer()
        let empty = PieceTree(original: ByteSource(bytes: [UInt8]()), add: add).inserting(Array("a\nb\nc".utf8), at: 0)
        let t1 = try #require(PieceTree(original: empty.original, add: add, spans: empty.spans()))
        #expect(t1.newlinesKnown && t1.newlineCount == 2)
        let small = PieceTree(Array("x\ny\n".utf8)).inserting(Array("z\n".utf8), at: 2)
        let t2 = try #require(PieceTree(original: small.original, add: small.add, spans: small.spans()))
        #expect(t2.newlinesKnown && t2.newlineCount == 3)
        #expect(t2.copyBytes(0..<t2.byteCount) == Array("x\nz\ny\n".utf8))
    }

    @Test func chunkCountsFromTreeMatchAScanOfTheSavedFile() throws {
        var tree = PieceTree(Self.lines(300_000))
        tree = tree.inserting(Array("\n\n\nabc\n".utf8), at: 65_530)
        tree = tree.deleting(140_000..<150_001)
        let counts = try #require(LineIndex.chunkCounts(sameTextAs: tree))
        let saved = ByteSource(bytes: tree.copyBytes(0..<tree.byteCount))
        #expect(counts == LineIndex.chunkCounts(saved, range: 0..<LineIndex.chunkCount(saved)))
        #expect(LineIndex.chunkCounts(sameTextAs: PieceTree(original: saved)) == nil)
    }

    @Test func largeTranscodeReportsProgressAndCanBeCancelled() throws {
        let path = tempPath("utf16-large.txt"), dir = tempPath("scratch-progress")
        defer { unlink(path); rmdirAll(dir) }
        mkdir(dir, 0o700)
        let line = Corpus.utf16("Café 日本 line\n", bigEndian: false, bom: false)
        var bytes: [UInt8] = [0xFF, 0xFE]
        while bytes.count < ByteSource.smallFileLimit + 1000 { bytes += line }
        writeFile(path, bytes)
        #expect(DocumentIO.needsLongTranscode(path: path))
        #expect(!DocumentIO.needsLongTranscode(path: path, encoding: .utf8))
        var seen: [Double] = []
        let loaded = try DocumentIO.load(path: path, scratchDirectory: dir, progress: { seen.append($0); return true })
        #expect(loaded.encoding.encoding == .utf16LE)
        #expect(loaded.transcodedPath != nil)
        #expect(seen.count >= 8 && seen == seen.sorted() && seen.last == 1)
        // Cancelled halfway: an error, and no scratch file is left behind.
        var calls = 0
        #expect(throws: DocumentIOError.cancelled) {
            try DocumentIO.load(path: path, scratchDirectory: dir, progress: { _ in calls += 1; return calls < 4 })
        }
        #expect(listDir(dir).filter { $0 != (loaded.transcodedPath.map { String($0.split(separator: "/").last!) } ?? "") }.isEmpty)
    }

    @Test func writeReportsProgress() throws {
        let path = tempPath("write-progress.txt")
        defer { unlink(path) }
        let tree = PieceTree(Self.lines(3 << 20))
        var seen: [Double] = []
        try DocumentIO.write(tree, as: .utf8, toPath: path, progress: { seen.append($0) })
        #expect(seen.count >= 2 && seen == seen.sorted() && seen.last == 1)
    }
}

func listDir(_ path: String) -> [String] {
    guard let d = opendir(path) else { return [] }
    defer { closedir(d) }
    var out: [String] = []
    while let e = readdir(d) {
        let name = withUnsafeBytes(of: e.pointee.d_name) { String(decoding: $0.prefix(Int(e.pointee.d_namlen)), as: UTF8.self) }
        if name != "." && name != ".." { out.append(name) }
    }
    return out
}

func rmdirAll(_ path: String) {
    for name in listDir(path) { unlink(path + "/" + name) }
    rmdir(path)
}

/// The guard must not hide real bugs: a write into a guarded read-only mapping still crashes. Checked in a child
/// process (fork) so the test runner survives.
@Suite struct MapGuardCrashTests {
    @Test func writeIntoGuardedMappingStillCrashes() throws {
        let path = tempPath("guard-write.txt")
        defer { unlink(path) }
        writeFile(path, LargeFileTests.lines(ByteSource.smallFileLimit))
        let src = try ByteSource(path: path)
        // fork() is unavailable to Swift; the child only stores one byte and dies.
        typealias Fork = @convention(c) () -> pid_t
        let fork = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork"), to: Fork.self)
        let pid = fork()
        if pid == 0 {
            UnsafeMutableRawPointer(mutating: src.base!).storeBytes(of: 1, as: UInt8.self)
            _exit(0)                                     // not reached
        }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        let signaled = (status & 0x7F) != 0 && (status & 0x7F) != 0x7F
        #expect(signaled)                                // killed by SIGBUS/SIGSEGV, not looping or exiting 0
    }
}
