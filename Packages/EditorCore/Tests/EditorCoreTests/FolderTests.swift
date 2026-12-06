import Foundation
import Testing
@testable import EditorCore

@Suite struct PathListTests {
    func b(_ s: String) -> [UInt8] { Array(s.utf8) }

    @Test func sortsDeduplicatesAndFinds() {
        let l = PathList([b("b.txt"), b("a/x.txt"), b("a.txt"), b("a/x.txt"), b("a-b/c")])
        #expect(l.paths == ["a-b/c", "a.txt", "a/x.txt", "b.txt"])
        #expect(l.contains(b("a/x.txt")))
        #expect(!l.contains(b("a")))
        #expect(l.find(b("a/y")).index == 3)
        #expect(l.nameStart(2) == 2)
    }

    @Test func directoryRangesAreContiguous() {
        var l = PathList([b("a/1"), b("a/b/2"), b("a.txt"), b("ab/3"), b("a-/4"), b("z")])
        #expect(l.range(under: b("a")).map(l.path) == ["a/1", "a/b/2"])
        #expect(l.range(under: b("a/b")).map(l.path) == ["a/b/2"])
        let removed = l.removeAll(under: b("a"))
        #expect(removed == 2)
        #expect(l.paths == ["a-/4", "a.txt", "ab/3", "z"])
    }

    @Test func insertRemoveAndCompaction() {
        var l = PathList()
        for i in 0..<3000 { let ok = l.insert(b(String(format: "dir%02d/file-%05d-with-a-longer-name.txt", i % 37, i))); #expect(ok) }
        let again = l.insert(b("dir00/file-00000-with-a-longer-name.txt"))
        #expect(!again)
        #expect(l.count == 3000)
        for i in 0..<2500 { let ok = l.remove(b(String(format: "dir%02d/file-%05d-with-a-longer-name.txt", i % 37, i))); #expect(ok) }
        #expect(l.count == 500)
        #expect(l.garbage < 1 << 17)          // compacted along the way
        let sorted = l.paths.map { Array($0.utf8) }
        #expect(sorted == sorted.sorted { $0.lexicographicallyPrecedes($1) })
        #expect(l.contains(b(String(format: "dir%02d/file-%05d-with-a-longer-name.txt", 2999 % 37, 2999))))
    }
}

@Suite struct IgnoreTests {
    func ignored(_ rules: String, _ path: String, dir: Bool = false) -> Bool {
        IgnoreStack([IgnoreFile(base: [], text: Array(rules.utf8))]).isIgnored(path, isDirectory: dir)
    }

    @Test func basics() {
        #expect(ignored("*.log", "a.log"))
        #expect(ignored("*.log", "x/y/a.log"))
        #expect(!ignored("*.log", "a.logx"))
        #expect(ignored("build/", "build", dir: true))
        #expect(!ignored("build/", "build"))
        #expect(ignored("build/", "x/build", dir: true))
        #expect(ignored("/build", "build", dir: true))
        #expect(!ignored("/build", "x/build", dir: true))
        #expect(ignored("doc/*.txt", "doc/a.txt"))
        #expect(!ignored("doc/*.txt", "doc/x/a.txt"))
        #expect(!ignored("doc/*.txt", "x/doc/a.txt"))
        #expect(ignored("a?c", "abc"))
        #expect(!ignored("a?c", "a/c"))
        #expect(ignored("[a-c]x", "bx"))
        #expect(!ignored("[!a-c]x", "bx"))
        #expect(ignored("# comment\n\n*.o\n", "m.o"))
        #expect(ignored("\\#lit", "#lit"))
    }

    @Test func doubleStar() {
        #expect(ignored("**/foo", "foo"))
        #expect(ignored("**/foo", "a/b/foo"))
        #expect(ignored("a/**/b", "a/b"))
        #expect(ignored("a/**/b", "a/x/y/b"))
        #expect(!ignored("a/**/b", "a/xb"))
        #expect(ignored("a/**", "a/x/y"))
        #expect(ignored("**/x/*.c", "p/q/x/m.c"))
    }

    @Test func negationLastMatchWins() {
        #expect(!ignored("*.log\n!keep.log", "keep.log"))
        #expect(ignored("*.log\n!keep.log", "drop.log"))
        #expect(ignored("!keep.log\n*.log", "keep.log"))
    }

    @Test func nestedFilesAreScoped() {
        let stack = IgnoreStack([IgnoreFile(base: [], text: Array("*.tmp\n".utf8)),
                                 IgnoreFile(base: Array("sub/".utf8), text: Array("/gen\n!x.tmp\n".utf8))])
        #expect(stack.isIgnored("a.tmp", isDirectory: false))
        #expect(!stack.isIgnored("sub/x.tmp", isDirectory: false))
        #expect(stack.isIgnored("sub/y.tmp", isDirectory: false))
        #expect(stack.isIgnored("sub/gen", isDirectory: true))
        #expect(!stack.isIgnored("gen", isDirectory: true))
        #expect(!stack.isIgnored("sub/z/gen", isDirectory: true))
    }
}

/// A temporary folder tree for scanner and index tests.
final class TempTree {
    let url: URL
    var root: String { url.path }

    init() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        url = u.resolvingSymlinksInPath()
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ rel: String, _ text: String = "x") throws {
        let f = url.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: f)
    }

    func write(_ rel: String, bytes: [UInt8]) throws {
        let f = url.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: f)
    }

    func remove(_ rel: String) throws { try FileManager.default.removeItem(at: url.appendingPathComponent(rel)) }
    func move(_ a: String, _ b: String) throws {
        try FileManager.default.moveItem(at: url.appendingPathComponent(a), to: url.appendingPathComponent(b))
    }
}

@Suite struct FolderScannerTests {
    @Test func walksWithExclusions() throws {
        let t = try TempTree()
        try t.write("README.md")
        try t.write(".env")
        try t.write(".DS_Store")
        try t.write(".git/config")
        try t.write(".hidden/x.txt")
        try t.write("src/main.swift")
        try t.write("src/logo.PNG")
        try t.write("src/gen/out.swift")
        try t.write("debug.log")
        try t.write("node_modules/pkg/index.js")
        try t.write(".gitignore", "*.log\nsrc/gen/\n")
        try t.write("src/.gitignore", "local.txt\n")
        try t.write("src/local.txt")
        try t.write("other/local.txt")
        try FileManager.default.createSymbolicLink(atPath: t.root + "/link.txt", withDestinationPath: t.root + "/README.md")
        try FileManager.default.createSymbolicLink(atPath: t.root + "/linkdir", withDestinationPath: t.root + "/src")
        let s = FolderScanner(root: t.root + "/", excludes: ["node_modules/"])
        let list = try #require(s.scan())
        #expect(list.paths == [".env", ".gitignore", "README.md", "link.txt", "other/local.txt", "src/.gitignore", "src/main.swift"])
        #expect(s.shouldIndex(Array("src/new.swift".utf8), isDirectory: false))
        #expect(!s.shouldIndex(Array("src/gen/new.swift".utf8), isDirectory: false))
        #expect(!s.shouldIndex(Array("src/local.txt".utf8), isDirectory: false))
        #expect(!s.shouldIndex(Array(".git/HEAD".utf8), isDirectory: false))
        #expect(!s.shouldIndex(Array("node_modules/a.js".utf8), isDirectory: false))
        // A subdirectory scan applies its parents' rules.
        let sub = try #require(s.scan(Array("src".utf8)))
        #expect(sub.paths == ["src/.gitignore", "src/main.swift"])
        let noGit = try #require(FolderScanner(root: t.root, useGitignore: false).scan())
        #expect(noGit.paths.contains("debug.log"))
        #expect(noGit.paths.contains("node_modules/pkg/index.js"))
    }

    @Test func indexAppliesChanges() throws {
        let t = try TempTree()
        try t.write("a.txt")
        try t.write("dir/b.txt")
        let index = FolderIndex(scanner: FolderScanner(root: t.root))
        #expect(!index.isBuilt)
        index.build()
        #expect(index.isBuilt)
        #expect(index.snapshot.paths == ["a.txt", "dir/b.txt"])

        try t.write("c.txt")
        #expect(index.apply([.init("c.txt")]))
        #expect(!index.apply([.init("c.txt")]))         // already there
        try t.move("dir", "moved")
        #expect(index.apply([.init("dir", rescan: true), .init("moved", rescan: true)]))
        #expect(index.snapshot.paths == ["a.txt", "c.txt", "moved/b.txt"])
        try t.remove("a.txt")
        #expect(index.apply([.init("a.txt")]))
        try t.write("x.log")
        #expect(index.apply([.init("x.log")]))
        #expect(index.snapshot.contains(Array("x.log".utf8)))
        try t.write(".gitignore", "*.log\n")
        #expect(index.apply([.init(".gitignore")]))      // rebuild with the new rules
        #expect(index.snapshot.paths == [".gitignore", "c.txt", "moved/b.txt"])
        try t.write("moved/deep/new.txt")
        #expect(index.apply([.init("moved/deep", rescan: true)]))
        #expect(index.snapshot.paths == [".gitignore", "c.txt", "moved/b.txt", "moved/deep/new.txt"])
    }

    @Test func indexHandlesKindChanges() throws {
        let t = try TempTree()
        try t.write("p")
        try t.write("q/inner.txt")
        let index = FolderIndex(scanner: FolderScanner(root: t.root))
        index.build()
        // File "p" becomes a directory, directory "q" becomes a file (one coalesced event each).
        try t.remove("p")
        try t.write("p/new.txt")
        try t.remove("q")
        try t.write("q")
        #expect(index.apply([.init("p", rescan: true), .init("q")]))
        #expect(index.snapshot.paths == ["p/new.txt", "q"])
    }
}

@Suite struct FuzzyPathTests {
    let list = PathList(["src/EditorView.swift", "src/Editor/View.swift", "docs/everything-else.md", "README.md",
                         "src/main.swift", "tests/EditorViewTests.swift", "a/b/c/d/e/v.swift"].map { Array($0.utf8) })

    func top(_ q: String) -> [String] { FuzzyPath.search(q, in: list, limit: 10).map { list.path($0.index) } }

    @Test func ranksNameMatchesFirst() {
        #expect(top("editorview").first == "src/EditorView.swift")
        #expect(top("ev").first == "docs/everything-else.md")       // a run at the name start beats an acronym
        #expect(top("ev").prefix(3).contains("src/EditorView.swift"))
        #expect(top("readme") == ["README.md"])
        #expect(top("main").first == "src/main.swift")
        #expect(top("zzz").isEmpty)
        #expect(top("evt").first == "tests/EditorViewTests.swift")
        #expect(Set(top("sev")).isSuperset(of: ["src/EditorView.swift", "src/Editor/View.swift"]))
    }

    @Test func positionsAndEmptyQuery() {
        let hit = FuzzyPath.search("mai", in: list).first!
        #expect(list.path(hit.index) == "src/main.swift")
        #expect(hit.positions == [4, 5, 6])
        #expect(FuzzyPath.search("", in: list, limit: 3).map(\.index) == [0, 1, 2])
        #expect(scalarOffsets([0, 3, 4], in: Array("é-ab".utf8)) == [0, 2, 3])
    }

    @Test func manyPathsInParallelMatchSequential() {
        var paths: [[UInt8]] = []
        for i in 0..<20000 { paths.append(Array("pkg\(i % 97)/module\(i % 13)/file\(i).swift".utf8)) }
        let big = PathList(paths)
        let par = FuzzyPath.search("m3f12", in: big, limit: 20, workers: 8)
        let seq = FuzzyPath.search("m3f12", in: big, limit: 20, workers: 1)
        #expect(par == seq)
        #expect(par.count == 20)
    }
}

@Suite struct FindInFilesTests {
    @Test func searchesFilesAndBuffers() async throws {
        let t = try TempTree()
        try t.write("a.txt", "one\nneedle two\nthree needle\n")
        try t.write("b.txt", "nothing here\n")
        try t.write("c/d.txt", "needle")
        try t.write("bin.dat2", bytes: [110, 101, 101, 100, 108, 101, 0, 1, 2])     // binary: skipped
        try t.write("open.txt", "no match on disk\n")
        let index = FolderIndex(scanner: FolderScanner(root: t.root))
        index.build()
        let files = index.snapshot
        let search = try #require(try TextSearch("needle"))
        var got: [FileMatches] = []
        let unsaved = PieceTree(Array("first\nsecond needle\n".utf8))
        let summary = try await FindInFiles.run(search, root: t.root, files: files, buffers: ["open.txt": unsaved]) { got += $0 }
        #expect(got.map { files.path($0.file) } == ["a.txt", "c/d.txt", "open.txt"])
        #expect(got[0].ranges == [4..<10, 21..<27])
        #expect(got[0].lines == [1, 2])
        #expect(got[2].fromBuffer && got[2].lines == [1])
        #expect(summary.matches == 4 && summary.filesMatched == 3 && summary.skippedBinary == 1)
        #expect(summary.filesSearched == 4)
        // Case-insensitive literal (folded in place for files read into the buffer) finds the same matches.
        var folded: [FileMatches] = []
        let ci = try #require(try TextSearch("NeEdLe", caseSensitive: false))
        _ = try await FindInFiles.run(ci, root: t.root, files: files, buffers: ["open.txt": unsaved]) { folded += $0 }
        #expect(folded.map(\.ranges) == got.map(\.ranges))
        #expect(folded.map(\.lines) == got.map(\.lines))
    }

    @Test func regexLimitsAndLargeOption() async throws {
        let t = try TempTree()
        for i in 0..<300 { try t.write(String(format: "f%03d.txt", i), "x1 x22 x333\n") }
        let index = FolderIndex(scanner: FolderScanner(root: t.root))
        index.build()
        let search = try #require(try TextSearch("x\\d{2,}", regex: true))
        var n = 0
        var opts = FindInFiles.Options()
        opts.totalLimit = 101
        let s = try await FindInFiles.run(search, root: t.root, files: index.snapshot, options: opts) { n += $0.reduce(0) { $0 + $1.ranges.count } }
        #expect(n == 101 && s.matches == 101 && s.limitReached)
        var all = 0
        _ = try await FindInFiles.run(search, root: t.root, files: index.snapshot) { all += $0.reduce(0) { $0 + $1.ranges.count } }
        #expect(all == 600)
    }
}
