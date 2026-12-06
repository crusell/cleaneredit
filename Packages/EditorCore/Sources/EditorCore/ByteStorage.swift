import Darwin

/// Read-only bytes of an original file: memory-mapped, or read into memory below `smallFileLimit` (PLAN 3.2).
/// Immutable after init, so it is safe to share across threads.
public final class ByteSource: @unchecked Sendable {
    public static let smallFileLimit = 8 << 20

    public let base: UnsafeRawPointer?
    public let count: Int
    public let isMapped: Bool
    /// Path of the backing file, for streaming reads (`LineIndex.build`). Nil for in-memory sources.
    public let path: String?

    public var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: base, count: count) }

    public init(bytes: some Collection<UInt8>) {
        count = bytes.count
        isMapped = false
        path = nil
        if count == 0 { base = nil; return }
        let p = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        UnsafeMutableRawBufferPointer(start: p, count: count).copyBytes(from: bytes)
        base = UnsafeRawPointer(p)
    }

    /// Opens `path`; maps it when it is at least `smallFileLimit` bytes (or when `forceMap`).
    public init(path: String, forceMap: Bool = false) throws(SystemError) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw SystemError.current }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw SystemError.current }
        let size = Int(st.st_size)
        count = size
        self.path = path
        if size == 0 { base = nil; isMapped = false; return }
        if size >= Self.smallFileLimit || forceMap {
            let p = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
            guard let p, p != MAP_FAILED else { throw SystemError.current }
            base = UnsafeRawPointer(p)
            isMapped = true
        } else {
            let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            var done = 0
            while done < size {
                let n = pread(fd, p + done, size - done, off_t(done))
                if n <= 0 {
                    p.deallocate()
                    throw n == 0 ? SystemError(code: EIO) : SystemError.current
                }
                done += n
            }
            base = UnsafeRawPointer(p)
            isMapped = false
        }
    }

    deinit {
        guard let base else { return }
        if isMapped { munmap(UnsafeMutableRawPointer(mutating: base), count) } else { base.deallocate() }
    }
}

/// Append-only add buffer (PLAN 3.2). Bytes never move once written, so a snapshot taken on one thread can
/// read them on another while the owner keeps appending. Appends must come from a single owner.
/// In-memory for now; the file-backed variant for large documents is Phase 3.
public final class AddBuffer: @unchecked Sendable {
    static let chunkShift = 22                      // 4 MB chunks
    static let chunkSize = 1 << chunkShift
    static let maxChunks = 1 << 14                  // 64 GB of appended text

    private let chunks: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    public private(set) var count = 0

    public init() {
        chunks = .allocate(capacity: Self.maxChunks)
        chunks.initialize(repeating: nil, count: Self.maxChunks)
    }

    deinit {
        for i in 0..<((count + Self.chunkSize - 1) >> Self.chunkShift) { chunks[i]?.deallocate() }
        chunks.deallocate()
    }

    /// Pointer to `offset`; the caller guarantees `[offset, offset+length)` lies in one chunk (pieces never span chunks).
    @inline(__always)
    public func pointer(at offset: Int) -> UnsafeRawPointer {
        UnsafeRawPointer(chunks[offset >> Self.chunkShift]!) + (offset & (Self.chunkSize - 1))
    }

    /// Appends bytes and returns pieces (each at most `PieceTree.maxPieceLength`, never spanning a chunk).
    public func append(_ bytes: UnsafeRawBufferPointer) -> [Piece] {
        var pieces: [Piece] = []
        var src = 0
        while src < bytes.count {
            let chunk = count >> Self.chunkShift
            precondition(chunk < Self.maxChunks, "add buffer full")
            if chunks[chunk] == nil { chunks[chunk] = .allocate(byteCount: Self.chunkSize, alignment: 16) }
            let inChunk = count & (Self.chunkSize - 1)
            let n = min(bytes.count - src, Self.chunkSize - inChunk, PieceTree.maxPieceLength)
            let dst = chunks[chunk]! + inChunk
            dst.copyMemory(from: bytes.baseAddress! + src, byteCount: n)
            pieces.append(Piece(source: .add, offset: count, length: n,
                                newlines: countNewlines(UnsafeRawPointer(dst), n)))
            count += n
            src += n
        }
        return pieces
    }
}

/// An errno value from a failed system call.
public struct SystemError: Error, Equatable, Sendable {
    public let code: Int32
    public init(code: Int32) { self.code = code }
    static var current: SystemError { SystemError(code: errno) }
}
