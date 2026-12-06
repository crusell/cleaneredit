import Foundation
import Testing
@testable import EditorCore

/// Reference: matches of `pattern` over the whole text as one subject.
func referenceMatches(_ pattern: String, _ hay: [UInt8], caseSensitive: Bool = true) throws -> [Range<Int>] {
    let re = try PCRE2Regex(pattern, options: caseSensitive ? [.multiline] : [.multiline, .caseInsensitive])
    let m = re.makeMatcher()
    var out: [Range<Int>] = []
    try hay.withUnsafeBytes { b in
        var pos = 0
        var afterEmpty = false
        while pos <= b.count {
            let opts = afterEmpty ? PCRE2Matcher.notEmptyAtStartAnchored : 0
            if case .match(let r) = try m.match(b, from: pos, options: opts) {
                out.append(r)
                pos = r.upperBound
                afterEmpty = r.isEmpty
            } else if afterEmpty {
                pos = PCRE2Matcher.advance(b, pos)
                afterEmpty = false
            } else {
                break
            }
        }
    }
    return out
}

/// A tree cut into many small pieces.
func fragmentedTree(_ bytes: [UInt8]) -> PieceTree {
    var t = PieceTree([UInt8]())
    var i = 0, k = 1
    while i < bytes.count {
        let n = min(bytes.count - i, k % 9 + 1)
        t = t.inserting(Array(bytes[i..<(i + n)]), at: t.byteCount)
        i += n
        k += 5
    }
    return t
}

/// Small windows and chunks, so every edge case of the windowing shows up in short texts.
func tinySearch(_ pattern: String, regex: Bool = true, caseSensitive: Bool = true) throws -> TextSearch {
    try #require(try TextSearch(SearchQuery(pattern, isRegex: regex, caseSensitive: caseSensitive), segment: 7, overlap: 3,
                                maxOverlap: 4096, chunkSize: 13, streamChunkSize: 11))
}

@Suite struct RegexSearchTests {
    static let patterns = ["a+", "b.*a", "^a", "a$", #"\bab\b"#, "(?<=a)b", "x*", #"a\nb"#, #"[\s\S]{3}"#, #"\s+"#,
                           "(a|b)c?", #"^$"#, "é+", #"\Aa"#, #"a\z"#, "\\R"]

    func randomText(_ rng: inout some RandomNumberGenerator) -> [UInt8] {
        let alphabet: [[UInt8]] = [[97], [98], [99], [10], [32], [13, 10], Array("é".utf8)]
        return (0..<Int.random(in: 0...300, using: &rng)).flatMap { _ in alphabet.randomElement(using: &rng)! }
    }

    @Test func windowedScanMatchesWholeSubject() throws {
        var rng = SystemRandomNumberGenerator()
        for p in Self.patterns {
            for _ in 0..<15 {
                let hay = randomText(&rng)
                let expected = try referenceMatches(p, hay)
                let s = try tinySearch(p)
                for t in [PieceTree(hay), fragmentedTree(hay)] {
                    var got: [Range<Int>] = []
                    try s.scan(t, starts: 0..<(t.byteCount + 1), context: .init(s)) { r, _, _ in got.append(r); return true }
                    #expect(got == expected, "pattern \(p)")
                }
            }
        }
    }

    @Test func parallelCountAndAllMatchesAgree() async throws {
        var rng = SystemRandomNumberGenerator()
        for p in Self.patterns {
            for _ in 0..<6 {
                let hay = randomText(&rng)
                let expected = try referenceMatches(p, hay)
                let s = try tinySearch(p)
                let t = fragmentedTree(hay)
                let n = try await s.count(in: t, from: Int.random(in: 0...hay.count, using: &rng), workers: 4)
                #expect(n == expected.count, "pattern \(p)")
                let all = try await s.allMatches(in: t, limit: 10_000, workers: 3)
                #expect(all == expected, "pattern \(p)")
            }
        }
    }

    @Test func literalCountInParallel() async throws {
        let hay = Array(String(repeating: "abcabc ab\n", count: 500).utf8)
        let s = try tinySearch("ab", regex: false)
        let n = try await s.count(in: fragmentedTree(hay), workers: 4)
        #expect(n == 1500)
        let ci = try tinySearch("AB", regex: false, caseSensitive: false)
        let all = try await ci.allMatches(in: PieceTree(hay), limit: 2000, workers: 4)
        #expect(all?.count == 1500)
        #expect(try await ci.allMatches(in: PieceTree(hay), limit: 100, workers: 4) == nil)
    }

    @Test func nextAndPreviousWrap() throws {
        let hay = Array("one two\nthree two\nfour".utf8)
        let t = fragmentedTree(hay)
        let s = try tinySearch(#"t\w+"#)
        #expect(try s.next(in: t, from: 0) == 4..<7)
        #expect(try s.next(in: t, from: 5) == 8..<13)
        #expect(try s.next(in: t, from: 18) == 4..<7)                     // wraps
        #expect(try s.next(in: t, from: 18, wrap: false) == nil)
        #expect(try s.previous(in: t, before: 18) == 14..<17)
        #expect(try s.previous(in: t, before: 13) == 8..<13)
        #expect(try s.previous(in: t, before: 3) == 14..<17)              // wraps to the last
        #expect(try s.previous(in: t, before: 3, wrap: false) == nil)
    }

    @Test func caseInsensitiveRegex() throws {
        let s = try #require(try TextSearch(SearchQuery("ÉTÉ", isRegex: true, caseSensitive: false)))
        #expect(try s.next(in: PieceTree(Array("un été".utf8)), from: 0) == 3..<8)
    }

    @Test func invalidPatternThrows() throws {
        #expect(throws: PCRE2Regex.Error.self) { try TextSearch(SearchQuery("(a", isRegex: true)) }
        #expect(try TextSearch(SearchQuery("", isRegex: true)) == nil)
    }

    /// PLAN 8 Phase 4: a pathological pattern is stopped by the match limit instead of hanging.
    @Test func pathologicalPatternIsStoppedByLimit() async throws {
        let line = String(repeating: "a", count: 40) + "!\n"
        let t = PieceTree(Array(String(repeating: line, count: 2000).utf8))
        let s = try #require(try TextSearch(SearchQuery("(a+)+$", isRegex: true)))
        let start = Date()
        await #expect(throws: PCRE2Regex.Error.tooExpensive) { _ = try await s.count(in: t, workers: 4) }
        #expect(throws: PCRE2Regex.Error.tooExpensive) { _ = try s.next(in: t, from: 0) }
        #expect(Date().timeIntervalSince(start) < 20)
        // Highlighting gives up (nil) with its tighter limit.
        #expect(s.matches(in: t, ranges: [0..<200]) == nil)
    }

    @Test func highlightRanges() throws {
        let t = PieceTree(Array("ab ab\nab".utf8))
        let s = try #require(try TextSearch(SearchQuery("ab", isRegex: true)))
        #expect(s.matches(in: t, ranges: [0..<4, 6..<8]) == [[0..<2, 3..<5], [6..<8]])
    }

    @Test func cancelledCountReturnsNil() async throws {
        let t = PieceTree(Array(String(repeating: "abc\n", count: 100_000).utf8))
        let s = try tinySearch("b")
        let task = Task { try await s.count(in: t, workers: 2) }
        task.cancel()
        #expect(try await task.value == nil)
    }
}

@Suite struct ReplaceAllTests {
    func apply(_ result: ReplaceAllResult?, to tree: PieceTree) throws -> PieceTree {
        switch try #require(result) {
        case .edits(let plan): return tree.replacing(plan.ranges, arena: plan.arena, slices: plan.slices)
        case .rewritten(let t, _, _): return t
        }
    }

    func string(_ t: PieceTree) -> String { String(decoding: t.copyBytes(0..<t.byteCount), as: UTF8.self) }

    @Test func templateParsing() {
        let t = ReplacementTemplate(regex: #"$2-${1}\1$$\n\t\\$x${a}"#)
        #expect(t.parts == [.group(2), .text(Array("-".utf8)), .group(1), .group(1), .text(Array("$\n\t\\$x${a}".utf8))])
        #expect(ReplacementTemplate(regex: "plain").constant == Array("plain".utf8))
        #expect(ReplacementTemplate(literal: "$1").constant == Array("$1".utf8))
    }

    @Test func regexGroupsInPieceEdits() async throws {
        let tree = PieceTree(Array("ann@ex.com, bob@ex.com".utf8))
        let s = try #require(try TextSearch(SearchQuery(#"(\w+)@(\w+)"#, isRegex: true)))
        let r = try await s.replaceAll(in: tree, with: ReplacementTemplate(regex: "$2:$1"), outputDirectory: nil)
        guard case .edits(let plan) = try #require(r) else { Issue.record("expected edits"); return }
        #expect(plan.ranges.count == 2)
        #expect(string(try apply(r, to: tree)) == "ex:ann.com, ex:bob.com")
    }

    /// Above `maxEdits` the text is streamed into a new original; the result is the same as piece edits.
    @Test func rewriteMatchesPieceEdits() async throws {
        var rng = SystemRandomNumberGenerator()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for (p, rep, regex) in [("b+", "<$0>", true), (#"(a)(c)?"#, "$2$1", true), ("x*", "-", true), ("\n", "\r\n", false),
                                ("ab", "", false), (#"\s+$"#, "", true)] {
            for _ in 0..<8 {
                let alphabet = Array("abc \n".utf8)
                let hay = (0..<Int.random(in: 0...400, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
                let tree = fragmentedTree(hay)
                let s = try tinySearch(p, regex: regex)
                let template = regex ? ReplacementTemplate(regex: rep) : ReplacementTemplate(literal: rep)
                let edits = try await s.replaceAll(in: tree, with: template, outputDirectory: nil, workers: 3)
                let streamed = try await s.replaceAll(in: tree, with: template, maxEdits: 0, outputDirectory: dir, workers: 3)
                let a = try apply(edits, to: tree), b = try apply(streamed, to: tree)
                #expect(string(a) == string(b), "pattern \(p)")
                if case .rewritten(let t, let n, _) = try #require(streamed) {
                    #expect(t.newlinesKnown && t.newlineCount == string(a).utf8.filter { $0 == 10 }.count)
                    if case .edits(let plan) = try #require(edits) { #expect(n == plan.ranges.count) }
                    #expect(t.add === tree.add)
                } else if case .edits(let plan) = try #require(streamed) {
                    #expect(plan.ranges.isEmpty)
                }
            }
        }
    }

    /// A rewrite whose output outgrows its chunk buffer, from malloc'd into mapped pages (`PageBuffer`).
    @Test func rewriteGrowsChunkOutput() async throws {
        let tree = PieceTree(Array(repeating: UInt8(ascii: "a"), count: 100_000))
        let s = try #require(try TextSearch(SearchQuery("a", isRegex: false)))
        let r = try await s.replaceAll(in: tree, with: ReplacementTemplate(literal: "0123456789"), maxEdits: 0,
                                       outputDirectory: nil)
        guard case .rewritten(let t, let n, _) = try #require(r) else { Issue.record("expected rewrite"); return }
        #expect(n == 100_000)
        #expect(t.copyBytes(0..<t.byteCount) == Array(String(repeating: "0123456789", count: 100_000).utf8))
    }

    /// A match from an earlier chunk that swallows the last chunk still leaves the empty match at the end.
    @Test func rewriteKeepsEmptyMatchAtEndAfterSwallowedChunk() async throws {
        let tree = fragmentedTree(Array("b".utf8) + [UInt8](repeating: 97, count: 40))
        let s = try tinySearch("a*")
        let template = ReplacementTemplate(regex: "-")
        let edits = try await s.replaceAll(in: tree, with: template, outputDirectory: nil, workers: 3)
        let streamed = try await s.replaceAll(in: tree, with: template, maxEdits: 0, outputDirectory: nil, workers: 3)
        let a = try apply(edits, to: tree), b = try apply(streamed, to: tree)
        #expect(string(a) == "-b--")
        #expect(string(b) == string(a))
    }

    @Test func largeRewriteGoesToFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let line = Array("2026 ERROR x\n".utf8)
        var bytes: [UInt8] = []
        while bytes.count < ByteSource.smallFileLimit + 1000 { bytes += line }
        let tree = PieceTree(bytes)
        let s = try #require(try TextSearch(SearchQuery("ERROR")))
        let r = try await s.replaceAll(in: tree, with: ReplacementTemplate(literal: "E"), maxEdits: 1000, outputDirectory: dir)
        guard case .rewritten(let t, let n, let path) = try #require(r) else { Issue.record("expected rewrite"); return }
        #expect(n == bytes.count / line.count)
        #expect(path?.hasPrefix(dir) == true)
        #expect(t.original.isMapped)
        #expect(t.byteCount == bytes.count - n * 4)
        #expect(t.newlineCount == n)
        #expect(t.copyBytes(0..<9) == Array("2026 E x\n".utf8))
    }

    @Test func replaceAllIsOneUndoStep() async throws {
        let b = EditBuffer(tree: PieceTree(Array("a b a b a".utf8)))
        let s = try #require(try TextSearch(SearchQuery("a")))
        let r = try await s.replaceAll(in: b.tree, with: ReplacementTemplate(literal: "xy"), outputDirectory: nil)
        guard case .edits(let plan) = try #require(r) else { Issue.record("expected edits"); return }
        b.apply(plan.ranges, arena: plan.arena, slices: plan.slices, name: "Replace All") { m in SelectionSet(Selection(caret: m.map(0))) }
        #expect(String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) == "xy b xy b xy")
        #expect(b.undoStack.count == 1 && b.undoName == "Replace All")
        b.undo()
        #expect(String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) == "a b a b a")
    }
}

@Suite struct FuzzyTests {
    @Test func subsequenceMatchesAtWordStarts() throws {
        let r = try #require(FuzzyMatch.match("gtl", "Go to Line"))
        #expect(r.positions == [0, 3, 6])
        #expect(FuzzyMatch.match("xyz", "Go to Line") == nil)
        #expect(FuzzyMatch.match("", "anything")?.score == 0)
    }

    @Test func rankingPrefersStartsRunsAndShortNames() {
        let names = ["Save As…", "Close Tab", "Save", "Select All Occurrences", "Show Minimap"]
        #expect(FuzzyMatch.rank("save", names, key: { $0 }).map(\.item).prefix(2) == ["Save", "Save As…"])
        #expect(FuzzyMatch.rank("sao", names, key: { $0 }).first?.item == "Select All Occurrences")
        #expect(FuzzyMatch.rank("mini", names, key: { $0 }).map(\.item) == ["Show Minimap"])
    }

    @Test func markdownHeadingsSkipFences() {
        let md = "# Title\ntext\n## Two ##\n```\n# not\n```\n#nospace\n###### Six\n"
        let hs = PieceTree(Array(md.utf8)).markdownHeadings()
        #expect(hs.map(\.title) == ["Title", "Two", "Six"])
        #expect(hs.map(\.level) == [1, 2, 6])
        #expect(hs[1].offset == 13)
    }
}

@Suite struct SingleReplaceTests {
    @Test func replacementForExactMatchOnly() throws {
        let t = PieceTree(Array("x=12 y=345".utf8))
        let s = try #require(try TextSearch(SearchQuery(#"(\w)=(\d+)"#, isRegex: true)))
        let template = ReplacementTemplate(regex: "$2:$1")
        #expect(try s.replacement(for: 5..<10, in: t, with: template) == Array("345:y".utf8))
        #expect(try s.replacement(for: 5..<9, in: t, with: template) == nil)
        #expect(try s.replacement(for: 6..<10, in: t, with: template) == nil)
        let lit = try #require(try TextSearch(SearchQuery("y=")))
        #expect(try lit.replacement(for: 5..<7, in: t, with: ReplacementTemplate(literal: "$1")) == Array("$1".utf8))
    }
}
