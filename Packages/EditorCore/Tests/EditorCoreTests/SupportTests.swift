import Darwin
import Testing
@testable import EditorCore

func tempPath(_ name: String) -> String {
    let dir = String(cString: getenv("TMPDIR") ?? strdup("/tmp/"))
    return dir + "editorcore-\(getpid())-\(name)"
}

func writeFile(_ path: String, _ bytes: [UInt8]) {
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    precondition(fd >= 0)
    bytes.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    close(fd)
}

@Suite struct TextWindowTests {
    @Test func mapsMultibyteAndInvalid() {
        // "a", "é" (2 bytes), "😀" (4 bytes, surrogate pair), invalid 0xFF, "b"
        let bytes: [UInt8] = [0x61, 0xC3, 0xA9, 0xF0, 0x9F, 0x98, 0x80, 0xFF, 0x62]
        let w = TextWindow(bytes: bytes, at: 100)
        #expect(w.string == "aé😀\u{FFFD}b")
        #expect(w.length == 6)
        #expect(w.byteOffset(forUTF16: 0) == 100)
        #expect(w.byteOffset(forUTF16: 1) == 101)
        #expect(w.byteOffset(forUTF16: 2) == 103)
        #expect(w.byteOffset(forUTF16: 4) == 107)
        #expect(w.byteOffset(forUTF16: 5) == 108)
        #expect(w.byteOffset(forUTF16: 6) == 109)
        #expect(w.utf16Offset(forByte: 103) == 2)
        #expect(w.utf16Offset(forByte: 107) == 4)
        #expect(w.utf16Offset(forByte: 0) == 0)       // clamped
        #expect(w.utf16Offset(forByte: 999) == 6)
    }

    @Test func rejectsOverlongAndSurrogates() {
        let w = TextWindow(bytes: [0xC0, 0xAF, 0xED, 0xA0, 0x80], at: 0)
        #expect(w.utf16.allSatisfy { $0 == 0xFFFD })
        #expect(w.length == 5)
    }

    @Test func windowAroundOffsetSnapsToCodePoints() {
        let text = Array(String(repeating: "日本語", count: 100).utf8)
        let t = PieceTree(text)
        let w = TextWindow(tree: t, around: 450, radius: 10)
        #expect(!UTF8Util.isContinuation(t.byte(at: w.range.lowerBound)))
        #expect(w.range.upperBound == t.byteCount || !UTF8Util.isContinuation(t.byte(at: w.range.upperBound)))
        #expect(w.range.contains(450))
    }

    @Test func graphemeNavigation() {
        let s = "ae\u{301}👨‍👩‍👧x"
        let t = PieceTree(Array(s.utf8))
        let w = TextWindow(tree: t, around: 0, radius: 100)
        let eEnd = 1 + 3                 // "e" + combining acute
        #expect(w.nextGrapheme(afterByte: 1) == eEnd)
        let family = Array("👨‍👩‍👧".utf8).count
        #expect(w.nextGrapheme(afterByte: eEnd) == eEnd + family)
        #expect(w.previousGrapheme(beforeByte: eEnd + family) == eEnd)
        #expect(w.previousGrapheme(beforeByte: eEnd) == 1)
    }

    @Test func linesForAccessibility() {
        // "ab\n" "é😀\n" "" : UTF-16 lengths 3, 4 (é 1, 😀 2, \n 1), then an empty last line.
        let w = TextWindow(bytes: Array("ab\né😀\n".utf8), at: 0)
        #expect(w.lineStarts() == [0, 3, 7])
        #expect(w.lineCount == 3)
        #expect(w.line(forUTF16: 0) == 0)
        #expect(w.line(forUTF16: 2) == 0)          // the "\n" belongs to its line
        #expect(w.line(forUTF16: 3) == 1)
        #expect(w.line(forUTF16: 6) == 1)
        #expect(w.line(forUTF16: 7) == 2)
        #expect(w.line(forUTF16: 99) == 2)         // clamped
        #expect(w.line(forUTF16: -5) == 0)
        #expect(w.utf16Range(forLine: 0) == 0..<3)
        #expect(w.utf16Range(forLine: 1) == 3..<7)
        #expect(w.utf16Range(forLine: 2) == 7..<7)
        #expect(w.utf16Range(forLine: 3) == nil)
        #expect(w.utf16Range(forLine: -1) == nil)
        // Round trip: every offset lies in the range of its line.
        for u in 0..<w.length { #expect(w.utf16Range(forLine: w.line(forUTF16: u))!.contains(u)) }
    }

    @Test func linesWithoutNewline() {
        let w = TextWindow(bytes: Array("one line".utf8), at: 40)
        #expect(w.lineCount == 1)
        #expect(w.utf16Range(forLine: 0) == 0..<8)
        #expect(w.line(forUTF16: 8) == 0)
    }
}

@Suite struct RegexTests {
    @Test func jitIsBuiltIn() { #expect(PCRE2Regex.jitAvailable) }

    @Test func matchesBytes() throws {
        let re = try PCRE2Regex(#"(\w+)@(\w+)\.com"#)
        let subject = Array("mail bob@example.com now".utf8)
        let r = try subject.withUnsafeBytes { try re.firstMatch(in: $0) }
        #expect(r == 5..<20)
        #expect(try subject.withUnsafeBytes { try re.firstMatch(in: $0, from: 6) } == 6..<20)
    }

    @Test func backreferenceLookaroundAndCase() throws {
        let re = try PCRE2Regex(#"(?<=\s)(\w)\1(?=x)"#, options: .caseInsensitive)
        let subject = Array("aa bbx CCX".utf8)
        #expect(try subject.withUnsafeBytes { try re.countMatches(in: $0) } == 2)
    }

    @Test func countAfterEmptyMatchFindsNonEmptyMatchAtSamePosition() throws {
        let re = try PCRE2Regex("x*|b")
        // Empty at 0, "b" at 0..<1, empty at 1 (pcre2demo semantics); multi-byte "é" is stepped over whole.
        #expect(try Array("b".utf8).withUnsafeBytes { try re.countMatches(in: $0) } == 3)
        #expect(try Array("é".utf8).withUnsafeBytes { try re.countMatches(in: $0) } == 2)
    }

    @Test func invalidUTF8SubjectDoesNotFail() throws {
        let re = try PCRE2Regex("b+")
        let subject: [UInt8] = [0x61, 0xFF, 0x62, 0x62, 0xC3]
        #expect(try subject.withUnsafeBytes { try re.firstMatch(in: $0) } == 2..<4)
    }

    @Test func compileErrorReported() {
        #expect(throws: PCRE2Regex.Error.self) { try PCRE2Regex("(unclosed") }
    }

    @Test func pathologicalPatternHitsLimit() throws {
        let re = try PCRE2Regex("(a+)+$", matchLimit: 10_000)
        let subject = Array((String(repeating: "a", count: 40) + "!").utf8)
        #expect(throws: PCRE2Regex.Error.tooExpensive) { try subject.withUnsafeBytes { try re.firstMatch(in: $0) } }
    }
}

@Suite struct ByteSourceTests {
    @Test func smallFileIsRead() throws {
        let p = tempPath("small")
        writeFile(p, Array("hi\nthere".utf8))
        defer { unlink(p) }
        let s = try ByteSource(path: p)
        #expect(!s.isMapped && s.count == 8)
        withExtendedLifetime(s) { #expect(Array(s.bytes) == Array("hi\nthere".utf8)) }
    }

    @Test func largeFileIsMappedAndIndexed() async throws {
        let p = tempPath("large")
        var bytes = [UInt8](repeating: 0x2E, count: ByteSource.smallFileLimit + 12345)
        for i in stride(from: 99, to: bytes.count, by: 100) { bytes[i] = 10 }
        writeFile(p, bytes)
        defer { unlink(p) }
        let s = try ByteSource(path: p)
        #expect(s.isMapped && s.count == bytes.count)
        let counts = await LineIndex.build(s)
        #expect(counts.reduce(0) { $0 + Int($1) } == bytes.count / 100)
        let t = PieceTree(original: s, chunkNewlines: counts)
        #expect(t.lineStart(1000) == 100_000)
        #expect(t.newlines(before: 100_000) == 1000)
    }

    @Test func missingFileThrows() {
        #expect(throws: SystemError(code: ENOENT)) { try ByteSource(path: "/nonexistent/x") }
    }

    @Test func cloneFile() throws {
        let src = tempPath("clone-src"), dst = tempPath("clone-dst")
        writeFile(src, Array("cloned".utf8))
        defer { unlink(src); unlink(dst) }
        try FileClone.clone(src, to: dst)
        let cloned = try ByteSource(path: dst)
        withExtendedLifetime(cloned) { #expect(Array(cloned.bytes) == Array("cloned".utf8)) }
    }

    @Test func footprintIsPositive() { #expect(MemoryStats.physFootprint() > 1 << 20) }
}
