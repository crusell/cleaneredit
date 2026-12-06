import Testing
@testable import EditorCore

/// Deterministic PRNG so failures reproduce.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func referenceLineStarts(_ b: [UInt8]) -> [Int] {
    var s = [0]
    for (i, c) in b.enumerated() where c == 10 { s.append(i + 1) }
    return s
}

func checkLines(_ t: PieceTree, _ model: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
    let starts = referenceLineStarts(model)
    #expect(t.newlineCount == starts.count - 1, sourceLocation: sourceLocation)
    for (line, s) in starts.enumerated() {
        #expect(t.lineStart(line) == s, sourceLocation: sourceLocation)
    }
    for off in stride(from: 0, through: model.count, by: max(1, model.count / 50)) {
        let expected = model[0..<off].filter { $0 == 10 }.count
        #expect(t.newlines(before: off) == expected, sourceLocation: sourceLocation)
    }
}

@Suite struct PieceTreeTests {
    @Test func emptyTree() {
        let t = PieceTree([UInt8]())
        #expect(t.byteCount == 0)
        #expect(t.newlineCount == 0)
        #expect(t.lineStart(0) == 0)
        #expect(t.nextNewline(from: 0) == .boundary)
        #expect(t.lineStart(containing: 0) == 0)
        let t2 = t.inserting(Array("a\nb".utf8), at: 0)
        #expect(t2.copyBytes(0..<3) == Array("a\nb".utf8))
        #expect(t2.newlineCount == 1)
    }

    @Test func insertDeleteBasics() {
        var t = PieceTree(Array("hello world".utf8))
        t = t.inserting(Array(",".utf8), at: 5)
        #expect(String(decoding: t.copyBytes(0..<t.byteCount), as: UTF8.self) == "hello, world")
        t = t.deleting(0..<7)
        #expect(String(decoding: t.copyBytes(0..<t.byteCount), as: UTF8.self) == "world")
        t = t.replacing(0..<5, with: Array("there\nnow".utf8))
        #expect(String(decoding: t.copyBytes(0..<t.byteCount), as: UTF8.self) == "there\nnow")
        #expect(t.newlineCount == 1)
        #expect(t.deleting(0..<t.byteCount).byteCount == 0)
    }

    @Test func snapshotsAreImmutable() {
        let a = PieceTree(Array("abc\ndef".utf8))
        let b = a.inserting(Array("XYZ\n".utf8), at: 2)
        let c = b.deleting(0..<3)
        #expect(a.copyBytes(0..<a.byteCount) == Array("abc\ndef".utf8))
        #expect(b.copyBytes(0..<b.byteCount) == Array("abXYZ\nc\ndef".utf8))
        #expect(c.copyBytes(0..<c.byteCount) == Array("YZ\nc\ndef".utf8))
        #expect(a.newlineCount == 1 && b.newlineCount == 2 && c.newlineCount == 2)
    }

    @Test func typingCoalescesPieces() {
        var t = PieceTree(Array("xy".utf8))
        for (i, ch) in "hello there".utf8.enumerated() { t = t.inserting([ch], at: 1 + i) }
        #expect(String(decoding: t.copyBytes(0..<t.byteCount), as: UTF8.self) == "xhello therey")
        #expect(t.pieceCount == 3)   // "x", typed run, "y"
    }

    @Test(arguments: [1, 2, 3, 4])
    func randomEditsMatchModel(seed: UInt64) {
        var rng = SplitMix(state: seed)
        var model: [UInt8] = (0..<20_000).map { _ in UInt8.random(in: 0...9, using: &rng) == 0 ? 10 : UInt8.random(in: 97...122, using: &rng) }
        var t = PieceTree(model)
        var snapshots: [(PieceTree, [UInt8])] = []
        for step in 0..<1500 {
            if Bool.random(using: &rng) || model.isEmpty {
                let at = Int.random(in: 0...model.count, using: &rng)
                let len = Int.random(in: 1...(step % 50 == 0 ? 5000 : 12), using: &rng)
                let ins: [UInt8] = (0..<len).map { _ in UInt8.random(in: 0...6, using: &rng) == 0 ? 10 : 65 }
                model.insert(contentsOf: ins, at: at)
                t = t.inserting(ins, at: at)
            } else {
                let a = Int.random(in: 0..<model.count, using: &rng)
                let b = min(model.count, a + Int.random(in: 1...(step % 70 == 0 ? 8000 : 20), using: &rng))
                model.removeSubrange(a..<b)
                t = t.deleting(a..<b)
            }
            if step % 300 == 0 { snapshots.append((t, model)) }
        }
        #expect(t.copyBytes(0..<t.byteCount) == model)
        _ = t.checkInvariants()
        checkLines(t, model)
        for (snap, m) in snapshots { #expect(snap.copyBytes(0..<snap.byteCount) == m) }
    }

    @Test func largeInsertBuildsBalancedTree() {
        let big = [UInt8](repeating: 0x41, count: 8 << 20)
        let t = PieceTree(Array("ab".utf8)).inserting(big, at: 1)
        #expect(t.byteCount == big.count + 2)
        #expect(t.checkInvariants() >= 2)
        #expect(t.byte(at: 0) == 0x61 && t.byte(at: t.byteCount - 1) == 0x62)
    }

    @Test func newlineSearch() {
        let text = Array("one\ntwo\n\nthree".utf8)
        let t = PieceTree(text)
        #expect(t.nextNewline(from: 0) == .found(3))
        #expect(t.nextNewline(from: 4) == .found(7))
        #expect(t.nextNewline(from: 8) == .found(8))
        #expect(t.nextNewline(from: 9) == .boundary)
        #expect(t.lineStart(containing: 2) == 0)
        #expect(t.lineStart(containing: 4) == 4)
        #expect(t.lineStart(containing: 9) == 9)
        #expect(t.lineStart(containing: 12) == 9)
    }

    @Test func newlineSearchAcrossLongLinesUsesCounts() {
        // A 300 KB line between two short ones: forces the tree path past the direct scan limit.
        var text = Array("a\n".utf8) + [UInt8](repeating: 0x78, count: 300_000) + Array("\nz".utf8)
        let t = PieceTree(text)
        #expect(t.nextNewline(from: 2) == .found(300_002))
        #expect(t.lineStart(containing: 300_001) == 2)
        #expect(t.lineStart(containing: 300_003) == 300_003)
        text.removeAll()
    }

    @Test func unknownCountsThenIndexApplied() async {
        let text: [UInt8] = (0..<400_000).map { $0 % 97 == 0 ? 10 : 0x61 }
        let src = ByteSource(bytes: text)
        var t = PieceTree(original: src)
        #expect(!t.newlinesKnown)
        #expect(t.nextNewline(from: 1, scanLimit: 10) == .found(97))
        // Edit before the index lands; counts must still come out right afterwards.
        t = t.inserting(Array("\n\n".utf8), at: 150_000).deleting(10..<70_000)
        var model = text
        model.insert(contentsOf: Array("\n\n".utf8), at: 150_000)
        model.removeSubrange(10..<70_000)
        let counts = await LineIndex.build(src, workers: 3)
        #expect(counts.count == LineIndex.chunkCount(src))
        let indexed = t.withNewlineCounts(counts)
        #expect(indexed.newlinesKnown)
        checkLines(indexed, model)
    }

    @Test func countNewlinesMatchesScalar() {
        var rng = SplitMix(state: 9)
        for n in [0, 1, 15, 63, 64, 65, 1000, 64 * 255, 64 * 255 + 17, 100_000] {
            let b: [UInt8] = (0..<n).map { _ in UInt8.random(in: 0...3, using: &rng) == 0 ? 10 : 32 }
            let expected = b.filter { $0 == 10 }.count
            #expect(b.withUnsafeBytes { countNewlines($0) } == expected)
        }
        let all = [UInt8](repeating: 10, count: 64 * 300)
        #expect(all.withUnsafeBytes { countNewlines($0) } == all.count)
    }

    @Test func lastNewlineFindsRightmost() {
        for n in [1, 15, 16, 17, 40] {
            for pos in 0..<n {
                var b = [UInt8](repeating: 0x20, count: n)
                b[pos] = 10
                if pos > 0 { b[pos / 2] = 10 }
                #expect(b.withUnsafeBytes { lastNewline($0.baseAddress!, n) } == pos)
            }
        }
    }
}
