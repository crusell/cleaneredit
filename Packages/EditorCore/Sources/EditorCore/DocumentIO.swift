import Darwin

/// A file read into a piece tree, with what was detected about it.
public struct LoadedText: Sendable {
    public let tree: PieceTree
    public let encoding: EncodingInfo
    public let lineEndings: LineEndingStats
    /// NUL bytes in the first block of a non-UTF-16 file: open read-only (PLAN 3.9).
    public let hasNUL: Bool
    /// Mapped source whose line index still has to be built in the background (PLAN 3.3); nil when counts are known.
    public let pendingIndex: ByteSource?
    /// Scratch file holding the transcoded UTF-8 text of a large non-UTF-8 file (owned by the caller).
    public let transcodedPath: String?
}

public enum DocumentIOError: Error, Equatable, Sendable {
    case system(SystemError)
    /// The bytes cannot be decoded in the requested encoding (UTF-16 with an odd byte count).
    case undecodable(TextEncoding)
    /// The text has a character the target encoding cannot represent, at this UTF-8 byte offset.
    case unrepresentable(byteOffset: Int)
    /// The progress callback stopped the load.
    case cancelled
}

/// Reading and writing documents in their encoding (PLAN 3.2, 3.9). Bytes only; no Foundation.
public enum DocumentIO {
    static let streamChunk = 1 << 20

    /// Loads `path`. UTF-8 files are mapped or read as they are (a BOM is dropped from the text and remembered).
    /// Other encodings are transcoded: into memory below `ByteSource.smallFileLimit`, else into a file in
    /// `scratchDirectory` that is then mapped. `encoding` forces an encoding (reopen with encoding).
    ///
    /// `add` is the add buffer for the tree (a file-backed one for large documents). `progress` is called with the
    /// fraction done while a large file is transcoded (PLAN 3.9: streamed, with progress); returning false cancels
    /// the load with `DocumentIOError.cancelled`.
    public static func load(path: String, encoding forced: TextEncoding? = nil, scratchDirectory: String? = nil,
                            add: AddBuffer? = nil,
                            progress: ((Double) -> Bool)? = nil) throws(DocumentIOError) -> LoadedText {
        let src: ByteSource
        do { src = try ByteSource(path: path) } catch { throw .system(error) }
        let all = src.bytes
        let sample = UnsafeRawBufferPointer(rebasing: all.prefix(EncodingDetector.sampleSize))
        let detected = EncodingDetector.detect(sample, totalCount: src.count)
        var info = detected.info
        if let forced {
            let bom = forced.bom
            info = EncodingInfo(forced, bom: !bom.isEmpty && all.count >= bom.count && Array(all.prefix(bom.count)) == bom)
        }
        let bomLength = info.hasBOM ? info.encoding.bom.count : 0
        // Detection returns early for UTF-16 without counting NULs; a forced single-byte or UTF-8 reopen still checks.
        let hasNUL = info.encoding.isUTF16 ? false : detected.info.encoding.isUTF16 ? sample.contains(0) : detected.hasNUL

        var tree: PieceTree
        var pending: ByteSource?
        var transcoded: String?
        if info.encoding == .utf8 {
            (tree, pending) = makeTree(src, add: add)
            if bomLength > 0 { tree = tree.deleting(0..<bomLength) }
        } else {
            let body = UnsafeRawBufferPointer(rebasing: all[bomLength...])
            var decoder = TextDecoder(info.encoding)
            if src.count < ByteSource.smallFileLimit || scratchDirectory == nil {
                var out: [UInt8] = []
                decoder.decode(body, into: &out)
                do { try decoder.finish(into: &out) } catch { throw .undecodable(info.encoding) }
                tree = PieceTree(out)
            } else {
                let dst = scratchDirectory! + "/" + randomName() + ".utf8"
                let fd = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw .system(.current) }
                var fdOpen = true
                do {
                    var out: [UInt8] = []
                    var off = 0
                    while off < body.count {
                        let n = min(streamChunk, body.count - off)
                        out.removeAll(keepingCapacity: true)
                        decoder.decode(UnsafeRawBufferPointer(rebasing: body[off..<(off + n)]), into: &out)
                        try writeAll(fd, out)
                        off += n
                        if let progress, !progress(Double(off) / Double(body.count)) { throw DocumentIOError.cancelled }
                    }
                    out.removeAll(keepingCapacity: true)
                    do { try decoder.finish(into: &out) } catch { throw DocumentIOError.undecodable(info.encoding) }
                    try writeAll(fd, out)
                    fdOpen = false
                    close(fd)
                    let utf8 = try ByteSource(path: dst)
                    (tree, pending) = makeTree(utf8, add: add)
                    transcoded = dst
                } catch {
                    if fdOpen { close(fd) }
                    unlink(dst)
                    if let e = error as? DocumentIOError { throw e }
                    throw .system(error as? SystemError ?? SystemError(code: EIO))
                }
            }
        }
        return LoadedText(tree: tree, encoding: info, lineEndings: LineEndingStats.detect(in: tree), hasNUL: hasNUL,
                          pendingIndex: pending, transcodedPath: transcoded)
    }

    /// Loads a hot-exit snapshot (PLAN 5): UTF-8 bytes exactly as stored, no encoding detection and no BOM
    /// stripping (the snapshot is the buffer's internal text; the document's encoding comes from the manifest).
    public static func loadSnapshot(path: String) throws(DocumentIOError) -> LoadedText {
        let src: ByteSource
        do { src = try ByteSource(path: path) } catch { throw .system(error) }
        let (tree, pending) = makeTree(src)
        return LoadedText(tree: tree, encoding: .utf8, lineEndings: LineEndingStats.detect(in: tree), hasNUL: false,
                          pendingIndex: pending, transcodedPath: nil)
    }

    /// A mapped source is indexed later in the background; a small one is indexed now.
    private static func makeTree(_ src: ByteSource, add: AddBuffer? = nil) -> (PieceTree, pending: ByteSource?) {
        let add = add ?? AddBuffer()
        return src.isMapped ? (PieceTree(original: src, add: add), src)
            : (PieceTree(original: src, add: add,
                         chunkNewlines: LineIndex.chunkCounts(src, range: 0..<LineIndex.chunkCount(src))), nil)
    }

    /// True if loading `path` as `encoding` (or the detected encoding) means transcoding a large file, which
    /// takes seconds per GB: the caller loads it in the background with progress (PLAN 3.9).
    public static func needsLongTranscode(path: String, encoding forced: TextEncoding? = nil) -> Bool {
        guard let src = try? ByteSource(path: path), src.count >= ByteSource.smallFileLimit else { return false }
        if let forced { return forced != .utf8 }
        let sample = UnsafeRawBufferPointer(rebasing: src.bytes.prefix(EncodingDetector.sampleSize))
        return EncodingDetector.detect(sample, totalCount: src.count).info.encoding != .utf8
    }

    /// Writes `tree` encoded as `info` to a new file at `path` (created or truncated) and fsyncs it. The atomic
    /// replace of the user's file is the caller's job (itemReplacementDirectory + replaceItemAt, PLAN 3.2).
    /// Streamed: about 1 MB is buffered at a time, whatever the document size. `progress` gets the fraction of
    /// the text written. Nothing is left at `path` on failure.
    public static func write(_ tree: PieceTree, as info: EncodingInfo, toPath path: String,
                             progress: ((Double) -> Void)? = nil) throws(DocumentIOError) {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw .system(.current) }
        let total = Double(max(1, tree.byteCount))
        do throws(DocumentIOError) {
            try encode(tree, as: info) { bytes, done throws(DocumentIOError) in
                try writeAll(fd, bytes)
                progress?(Double(done) / total)
            }
            guard fsync(fd) == 0 else { throw DocumentIOError.system(.current) }
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
        guard close(fd) == 0 else { unlink(path); throw .system(.current) }
    }

    /// The encoded bytes of `tree` (tests and small documents).
    public static func encodedBytes(_ tree: PieceTree, as info: EncodingInfo) throws(DocumentIOError) -> [UInt8] {
        var all: [UInt8] = []
        try encode(tree, as: info) { bytes, _ throws(DocumentIOError) in all.append(contentsOf: bytes) }
        return all
    }

    /// First offset the target encoding cannot represent, or nil if `tree` encodes cleanly.
    public static func firstUnrepresentable(_ tree: PieceTree, in encoding: TextEncoding) -> Int? {
        guard encoding != .utf8 else { return nil }
        do {
            try encode(tree, as: EncodingInfo(encoding)) { _, _ throws(DocumentIOError) in }
            return nil
        } catch {
            if case .unrepresentable(let o) = error { return o }
            return nil
        }
    }

    /// Streams the encoded bytes of `tree` to `sink` in batches of about 1 MB, with the text bytes done so far.
    static func encode(_ tree: PieceTree, as info: EncodingInfo,
                       _ sink: ([UInt8], Int) throws(DocumentIOError) -> Void) throws(DocumentIOError) {
        var out: [UInt8] = info.hasBOM ? info.encoding.bom : []
        out.reserveCapacity(streamChunk * 2 + 16)
        var encoder = info.encoding == .utf8 ? nil : TextEncoder(info.encoding)
        var failure: DocumentIOError?
        var done = 0
        tree.forEachChunk(in: 0..<tree.byteCount) { chunk in
            do {
                if encoder != nil { try encoder!.encode(chunk, into: &out) } else { out.append(contentsOf: chunk) }
                done += chunk.count
                if out.count >= streamChunk {
                    try sink(out, done)
                    out.removeAll(keepingCapacity: true)
                }
            } catch let e as EncodingError {
                failure = .unrepresentable(byteOffset: e.byteOffset)
                return false
            } catch let e as DocumentIOError {
                failure = e
                return false
            } catch {
                failure = .system(SystemError(code: EIO))
                return false
            }
            return true
        }
        if let failure { throw failure }
        do { try encoder?.finish(into: &out) } catch { throw .unrepresentable(byteOffset: error.byteOffset) }
        if !out.isEmpty { try sink(out, done) }
    }

    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws(DocumentIOError) {
        var done = 0
        let ok = bytes.withUnsafeBytes { p -> Bool in
            while done < p.count {
                let n = Darwin.write(fd, p.baseAddress! + done, p.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                done += n
            }
            return true
        }
        if !ok { throw .system(.current) }
    }

    static func randomName() -> String {
        (0..<4).map { _ in String(arc4random(), radix: 16) }.joined()
    }
}
