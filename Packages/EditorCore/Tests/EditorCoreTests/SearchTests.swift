import Testing
@testable import EditorCore

@Suite struct LiteralSearchTests {
    /// Naive non-overlapping matches, for comparison.
    func naive(_ hay: [UInt8], _ needle: [UInt8], fold: Bool) -> [Int] {
        func f(_ b: UInt8) -> UInt8 { fold ? LiteralSearch.fold(b) : b }
        let h: [UInt8] = hay.map(f), n: [UInt8] = needle.map(f)
        var out: [Int] = []
        var i = 0
        while i + n.count <= h.count {
            if Array(h[i..<(i + n.count)]) == n { out.append(i); i += n.count } else { i += 1 }
        }
        return out
    }

    /// A tree cut into many small pieces, so matches straddle piece boundaries.
    func fragmented(_ bytes: [UInt8]) -> PieceTree {
        var t = PieceTree([UInt8]())
        var i = 0
        var k = 1
        while i < bytes.count {
            let n = min(bytes.count - i, k % 7 + 1)
            t = t.inserting(Array(bytes[i..<(i + n)]), at: t.byteCount)
            i += n
            k += 3
        }
        return t
    }

    @Test func matchesNaiveAcrossPieces() {
        var rng = SystemRandomNumberGenerator()
        let alphabet = Array("abAB \n".utf8)
        for _ in 0..<40 {
            let hay = (0..<Int.random(in: 0...400, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
            let needle = (0..<Int.random(in: 1...4, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
            let t = fragmented(hay)
            for cs in [true, false] {
                let s = LiteralSearch(needle, caseSensitive: cs)
                let expected = naive(hay, needle, fold: !cs)
                #expect(s.matches(in: t, range: 0..<t.byteCount).map(\.lowerBound) == expected)
                #expect(s.count(in: t) == expected.count)
                #expect(s.next(in: t, from: 0, wrap: false)?.lowerBound == expected.first)
            }
        }
    }

    @Test func nextAndPreviousWrap() {
        let t = fragmented(Array("one two one two one".utf8))
        let s = LiteralSearch("one")
        #expect(s.next(in: t, from: 1) == 8..<11)
        #expect(s.next(in: t, from: 17) == 0..<3)                 // wraps
        #expect(s.next(in: t, from: 17, wrap: false) == nil)
        #expect(s.previous(in: t, before: 16) == 8..<11)
        #expect(s.previous(in: t, before: 2) == 16..<19)          // wraps
        #expect(s.previous(in: t, before: 2, wrap: false) == nil)
        #expect(LiteralSearch("").next(in: t, from: 0) == nil)
        #expect(LiteralSearch("ONE", caseSensitive: false).next(in: t, from: 0) == 0..<3)
        #expect(LiteralSearch("ONE").next(in: t, from: 0) == nil)
    }

    @Test func windowsLargerThanOneMegabyte() {
        var bytes = [UInt8](repeating: 0x2E, count: (LiteralSearch.windowSize * 5) / 2)
        let positions = [0, LiteralSearch.windowSize - 2, LiteralSearch.windowSize * 2 - 1, bytes.count - 4]
        for p in positions { bytes.replaceSubrange(p..<(p + 4), with: Array("NEED".utf8)) }
        let t = PieceTree(bytes)
        let s = LiteralSearch("need", caseSensitive: false)
        #expect(s.matches(in: t, range: 0..<t.byteCount).map(\.lowerBound) == positions)
        #expect(s.previous(in: t, before: t.byteCount)?.lowerBound == positions[3])
        #expect(s.previous(in: t, before: positions[3])?.lowerBound == positions[2])
        #expect(s.previous(in: t, before: positions[2] + 3)?.lowerBound == positions[1])
        #expect(s.next(in: t, from: positions[1] + 1)?.lowerBound == positions[2])
        #expect(s.count(in: t, isCancelled: { true }) == nil)
    }
}
