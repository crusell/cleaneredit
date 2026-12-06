import Darwin
import Testing
@testable import EditorCore

/// The round-trip corpus (PLAN 8, Phase 1 exit criterion). Generated here so the tests need no fixtures;
/// `scripts/gen-fixtures.sh` writes the same kinds of files to `Fixtures/encodings/` for manual use, and
/// those are round-tripped too when present.
enum Corpus {
    static let text = "Plain ASCII line\nCafé naïve résumé — “quotes” €5\n日本語のテキスト 😀 👨‍👩‍👧\nlast line"

    static func utf16(_ s: String, bigEndian: Bool, bom: Bool) -> [UInt8] {
        var out: [UInt8] = bom ? (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) : []
        for u in s.utf16 {
            if bigEndian { out += [UInt8(u >> 8), UInt8(u & 0xFF)] } else { out += [UInt8(u & 0xFF), UInt8(u >> 8)] }
        }
        return out
    }

    static func latin1(_ s: String) -> [UInt8] { s.unicodeScalars.map { UInt8($0.value) } }

    /// (name, file bytes, expected detection)
    static var samples: [(String, [UInt8], EncodingInfo)] {
        let latin = "Caf\u{E9} na\u{EF}ve r\u{E9}sum\u{E9} \u{A9} \u{BD}\n\u{C5}ngstr\u{F6}m \u{FC}ber\n"
        var cp1252 = latin1(latin)
        cp1252 += [0x93, 0x71, 0x94, 0x20, 0x80, 0x35, 0x20, 0x96, 0x20, 0x81, 0x8D, 0x8F, 0x90, 0x9D, 0x0A]  // “q” €5 – + undefined bytes
        var allBytes1252: [UInt8] = Array(0x80...0xFF)
        allBytes1252 += Array("\nplain tail\n".utf8)
        var invalid = Array("valid é and 日本 then invalid: ".utf8)
        invalid += [0xFF, 0xFE, 0xC0, 0xAF, 0xED, 0xA0, 0x80, 0xF8, 0x80, 0x20, 0xE2, 0x82, 0x0A]   // stray, overlong, surrogate, truncated
        invalid += Array("more ü text\n".utf8) + [0x80]
        let loneSurrogate: [UInt8] = [0xFF, 0xFE, 0x61, 0x00, 0x00, 0xD8, 0x62, 0x00, 0x00, 0xDC, 0x0A, 0x00, 0x3D, 0xD8, 0x00, 0xDE]
        return [
            ("utf8", Array(text.utf8), .utf8),
            ("utf8-bom", [0xEF, 0xBB, 0xBF] + Array(text.utf8), EncodingInfo(.utf8, bom: true)),
            ("utf16le-bom", utf16(text, bigEndian: false, bom: true), EncodingInfo(.utf16LE, bom: true)),
            ("utf16be-bom", utf16(text, bigEndian: true, bom: true), EncodingInfo(.utf16BE, bom: true)),
            ("utf16le-nobom", utf16("Hello UTF-16 without a BOM\r\nsecond line\r\n", bigEndian: false, bom: false), EncodingInfo(.utf16LE)),
            ("utf16be-nobom", utf16("Hello UTF-16 big endian\nline two\n", bigEndian: true, bom: false), EncodingInfo(.utf16BE)),
            ("utf16le-crlf-bom", utf16("one\r\ntwo\r\nthree 😀\r\n", bigEndian: false, bom: true), EncodingInfo(.utf16LE, bom: true)),
            ("utf16le-lone-surrogates", loneSurrogate, EncodingInfo(.utf16LE, bom: true)),
            ("latin1", latin1(latin), EncodingInfo(.windows1252)),
            ("cp1252", cp1252, EncodingInfo(.windows1252)),
            ("cp1252-all-high-bytes", allBytes1252, EncodingInfo(.windows1252)),
            ("crlf", Array("first\r\nsecond\r\nthird\r\n".utf8), .utf8),
            ("cr-only", Array("classic\rmac\rline endings\r".utf8), .utf8),
            ("mixed-endings", Array("lf\ncrlf\r\ncr\rlf again\n\r\n\n\rend".utf8), .utf8),
            ("invalid-utf8", invalid, .utf8),
            ("no-final-newline", Array("no newline at end".utf8), .utf8),
            ("empty", [], .utf8),
            ("only-bom", [0xEF, 0xBB, 0xBF], EncodingInfo(.utf8, bom: true)),
            ("nul-binary", [0x41, 0x00, 0x42, 0x43, 0x0A, 0x00, 0x00, 0x01, 0x02, 0x44, 0xFF], .utf8),
        ]
    }
}

func readFile(_ path: String) -> [UInt8] {
    let src = try! ByteSource(path: path)
    return Array(src.bytes)
}

func fileText(_ t: PieceTree) -> [UInt8] { t.copyBytes(0..<t.byteCount) }

@Suite struct EncodingDetectionTests {
    @Test func detectsCorpus() {
        for (name, bytes, expected) in Corpus.samples {
            let r = bytes.withUnsafeBytes { EncodingDetector.detect($0, totalCount: bytes.count) }
            #expect(r.info == expected, "\(name)")
            #expect(r.hasNUL == (name == "nul-binary"), "\(name)")
        }
    }

    @Test func oddLengthIsNotUTF16() {
        let bytes: [UInt8] = [0xFF, 0xFE, 0x61, 0x00, 0x62]
        let r = bytes.withUnsafeBytes { EncodingDetector.detect($0, totalCount: 5) }
        #expect(r.info.encoding != .utf16LE)
    }

    @Test func truncatedSequenceAtSampleEndIsNotInvalid() {
        let bytes = Array("aé".utf8).dropLast()      // sample cut inside "é"
        let r = Array(bytes).withUnsafeBytes { EncodingDetector.detect($0, totalCount: 1000) }
        #expect(r.info == .utf8)
    }
}

@Suite struct TranscoderTests {
    func decode(_ bytes: [UInt8], _ e: TextEncoding, chunk: Int) throws -> [UInt8] {
        var d = TextDecoder(e)
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let n = min(chunk, bytes.count - i)
            Array(bytes[i..<(i + n)]).withUnsafeBytes { d.decode($0, into: &out) }
            i += n
        }
        try d.finish(into: &out)
        return out
    }

    func encode(_ bytes: [UInt8], _ e: TextEncoding, chunk: Int) throws -> [UInt8] {
        var enc = TextEncoder(e)
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            let n = min(chunk, bytes.count - i)
            try Array(bytes[i..<(i + n)]).withUnsafeBytes { try enc.encode($0, into: &out) }
            i += n
        }
        try enc.finish(into: &out)
        return out
    }

    @Test func utf16RoundTripsAcrossEveryChunkSize() throws {
        for be in [false, true] {
            let e: TextEncoding = be ? .utf16BE : .utf16LE
            let file = Corpus.utf16(Corpus.text, bigEndian: be, bom: false)
            for chunk in [1, 2, 3, 5, 7, 64] {
                let utf8 = try decode(file, e, chunk: chunk)
                #expect(utf8 == Array(Corpus.text.utf8))
                #expect(try encode(utf8, e, chunk: chunk) == file)
            }
        }
    }

    @Test func unpairedSurrogatesSurviveAsWTF8() throws {
        let file: [UInt8] = [0x00, 0xD8, 0x61, 0x00, 0x00, 0xDC, 0x3D, 0xD8]     // hi, 'a', lo, hi at end
        let utf8 = try decode(file, .utf16LE, chunk: 1)
        #expect(utf8 == [0xED, 0xA0, 0x80, 0x61, 0xED, 0xB0, 0x80, 0xED, 0xA0, 0xBD])
        #expect(try encode(utf8, .utf16LE, chunk: 1) == file)
    }

    @Test func oddUTF16Throws() {
        #expect(throws: DecodingError.self) { try decode([0x61, 0x00, 0x62], .utf16LE, chunk: 2) }
    }

    @Test func singleByteEncodingsRoundTripEveryByte() throws {
        let all = (0...255).map { UInt8($0) }
        for e in [TextEncoding.windows1252, .isoLatin1] {
            let utf8 = try decode(all, e, chunk: 7)
            #expect(String(validating: utf8, as: UTF8.self) != nil)
            #expect(try encode(utf8, e, chunk: 3) == all, "\(e)")
        }
        #expect(try decode([0x80, 0x93], .windows1252, chunk: 1) == Array("€“".utf8))
    }

    @Test func unrepresentableReportsOffset() {
        let utf8 = Array("abc日本".utf8)
        #expect(throws: EncodingError(byteOffset: 3)) { try encode(utf8, .windows1252, chunk: 2) }
        #expect(throws: EncodingError(byteOffset: 1)) { try encode([0x61, 0xFF], .utf16LE, chunk: 1) }
        #expect(throws: EncodingError(byteOffset: 0)) { try encode([0xED, 0xA0, 0x80], .isoLatin1, chunk: 1) }
    }
}

@Suite struct RoundTripTests {
    func roundTrip(_ name: String, _ bytes: [UInt8], scratch: String? = nil) throws -> LoadedText {
        let src = tempPath("rt-\(name)")
        let dst = tempPath("rt-\(name).out")
        defer { unlink(src); unlink(dst) }
        writeFile(src, bytes)
        let loaded = try DocumentIO.load(path: src, scratchDirectory: scratch)
        try DocumentIO.write(loaded.tree, as: loaded.encoding, toPath: dst)
        #expect(readFile(dst) == bytes, "\(name) is not byte-identical after open and save")
        if let t = loaded.transcodedPath { unlink(t) }
        return loaded
    }

    @Test func corpusIsByteIdentical() throws {
        for (name, bytes, expected) in Corpus.samples {
            let loaded = try roundTrip(name, bytes)
            #expect(loaded.encoding == expected, "\(name)")
        }
    }

    @Test func decodedTextIsRight() throws {
        let le = try roundTrip("t-le", Corpus.utf16(Corpus.text, bigEndian: false, bom: true))
        #expect(fileText(le.tree) == Array(Corpus.text.utf8))
        let bom = try roundTrip("t-bom", [0xEF, 0xBB, 0xBF] + Array("x\n".utf8))
        #expect(fileText(bom.tree) == Array("x\n".utf8))          // BOM is not part of the text
        let cp = try roundTrip("t-cp", [0x93, 0x68, 0x69, 0x94, 0x80])
        #expect(fileText(cp.tree) == Array("“hi”€".utf8))
        let nul = try roundTrip("t-nul", [0x41, 0x00, 0x42])
        #expect(nul.hasNUL)
    }

    @Test func lineEndingsAreDetected() throws {
        #expect(try roundTrip("le-crlf", Array("a\r\nb\r\nc\n".utf8)).lineEndings.majority == .crlf)
        let mixed = try roundTrip("le-mixed", Array("a\nb\r\nc\rd\n".utf8)).lineEndings
        #expect(mixed == LineEndingStats(lf: 2, crlf: 1, cr: 1) && mixed.isMixed && mixed.majority == .lf)
        #expect(try roundTrip("le-u16", Corpus.utf16("a\r\nb\r\n", bigEndian: true, bom: true)).lineEndings.majority == .crlf)
    }

    /// Large files take the mapped path (UTF-8) and the transcode-to-scratch-file path (UTF-16).
    @Test func largeFilesAreByteIdentical() throws {
        var body: [UInt8] = []
        let line = Array("2026-12-06 INFO café 日本 😀 line\r\n".utf8)
        while body.count < ByteSource.smallFileLimit + 1000 { body += line }
        body += [0xFF, 0x0A]                                       // an invalid byte near the end
        let utf8 = try roundTrip("big-utf8", body)
        #expect(utf8.pendingIndex != nil && utf8.encoding == .utf8)

        let dir = tempPath("scratch")
        mkdir(dir, 0o700)
        defer { rmdir(dir) }
        let unit = "UTF-16 line café 😀\r\n"
        let text = String(repeating: unit, count: ByteSource.smallFileLimit / (unit.utf16.count * 2) + 10)
        let u16 = try roundTrip("big-utf16", Corpus.utf16(text, bigEndian: false, bom: true), scratch: dir)
        #expect(u16.transcodedPath != nil && u16.encoding == EncodingInfo(.utf16LE, bom: true))
    }

    @Test func editedUTF16SavesInItsEncoding() throws {
        let src = tempPath("edit16")
        let dst = tempPath("edit16.out")
        defer { unlink(src); unlink(dst) }
        writeFile(src, Corpus.utf16("ab\r\n", bigEndian: false, bom: true))
        let loaded = try DocumentIO.load(path: src)
        let edited = loaded.tree.inserting(Array("😀".utf8), at: 1)
        try DocumentIO.write(edited, as: loaded.encoding, toPath: dst)
        #expect(readFile(dst) == Corpus.utf16("a😀b\r\n", bigEndian: false, bom: true))
    }

    @Test func unrepresentableEditFailsAndLeavesNoFile() throws {
        let t = PieceTree(Array("ok 日本".utf8))
        let dst = tempPath("unrep.out")
        #expect(throws: DocumentIOError.unrepresentable(byteOffset: 3)) {
            try DocumentIO.write(t, as: EncodingInfo(.windows1252), toPath: dst)
        }
        #expect(access(dst, F_OK) != 0)
        #expect(DocumentIO.firstUnrepresentable(t, in: .windows1252) == 3)
        #expect(DocumentIO.firstUnrepresentable(t, in: .utf16BE) == nil)
    }

    @Test func forcedEncoding() throws {
        let src = tempPath("forced")
        defer { unlink(src) }
        writeFile(src, Corpus.latin1("\u{93}x"))                  // 0x93: “ in 1252, a C1 control in Latin-1
        #expect(fileText(try DocumentIO.load(path: src, encoding: .isoLatin1).tree) == [0xC2, 0x93, 0x78])
        writeFile(src, [0x61, 0x00, 0x62])
        #expect(throws: DocumentIOError.undecodable(.utf16LE)) { try DocumentIO.load(path: src, encoding: .utf16LE) }
    }

    /// Files written by scripts/gen-fixtures.sh, when they exist.
    @Test func fixtureCorpusIsByteIdentical() throws {
        // #filePath is <repo>/Packages/EditorCore/Tests/EditorCoreTests/EncodingTests.swift
        let parts = String(#filePath).split(separator: "/", omittingEmptySubsequences: false).dropLast(5)
        let root = parts.joined(separator: "/") + "/Fixtures/encodings"
        guard let dir = opendir(root) else { return }
        defer { closedir(dir) }
        var count = 0
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard !name.hasPrefix(".") else { continue }
            let path = root + "/" + name
            let dst = tempPath("fx-\(name)")
            defer { unlink(dst) }
            let loaded = try DocumentIO.load(path: path)
            try DocumentIO.write(loaded.tree, as: loaded.encoding, toPath: dst)
            #expect(readFile(dst) == readFile(path), "\(name)")
            count += 1
        }
        #expect(count > 0)
    }
}

@Suite struct LineEndingTests {
    @Test func detection() {
        #expect(LineEndingStats.detect(in: PieceTree(Array("".utf8))).majority == .lf)
        #expect(LineEndingStats.detect(in: PieceTree(Array("a\rb\rc\r\n".utf8))) == LineEndingStats(lf: 0, crlf: 1, cr: 2))
        #expect(LineEndingStats.detect(in: PieceTree(Array("a\rb\rc\r\n".utf8))).majority == .cr)
        // CR LF split across the sample limit counts as CRLF.
        #expect(LineEndingStats.detect(in: PieceTree(Array("ab\r\n".utf8)), limit: 3) == LineEndingStats(crlf: 1))
    }

    @Test func normalizing() {
        #expect(Array("a\nb\r\nc\rd".utf8).normalizingLineEndings(to: .crlf) == Array("a\r\nb\r\nc\r\nd".utf8))
        #expect(Array("a\r\n\r\n".utf8).normalizingLineEndings(to: .lf) == Array("a\n\n".utf8))
    }
}
