import CMapGuard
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
    /// Map-guard slot of a mapped source (`CMapGuard`), or -1.
    private var guardSlot: Int32 = -1
    /// False for a borrowed buffer (`init(borrowing:)`), which the caller keeps alive and frees.
    private var ownsMemory = true

    private static let guardInstalled: Bool = ce_mapguard_install() == 0

    /// Pages of the mapping that vanished because the file was truncated by someone else and were replaced with
    /// zeros (PLAN 3.2 truncation safety). Nonzero means the text read from this source is no longer the file's.
    public var faultCount: Int { guardSlot >= 0 ? Int(ce_mapguard_faults(guardSlot)) : 0 }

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
    ///
    /// Mappings are private. On APFS and HFS+ a private mapping keeps reading the old bytes after another process
    /// truncates or rewrites the file (measured, Phase 3); on other file systems (ExFAT measured, likely FAT and
    /// network shares) reading a page past the new end raises SIGBUS. Every mapping is registered with the map
    /// guard (`CMapGuard`), which turns that into zero-filled pages and a nonzero `faultCount`.
    /// `shared` (tests only) maps shared, which faults on truncation on every file system.
    public convenience init(path: String, forceMap: Bool = false) throws(SystemError) {
        try self.init(path: path, forceMap: forceMap, shared: false)
    }

    init(path: String, forceMap: Bool = false, shared: Bool) throws(SystemError) {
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
            let p = mmap(nil, size, PROT_READ, shared ? MAP_SHARED : MAP_PRIVATE, fd, 0)
            guard let p, p != MAP_FAILED else { throw SystemError.current }
            base = UnsafeRawPointer(p)
            isMapped = true
            if Self.guardInstalled { guardSlot = ce_mapguard_add(p, size) }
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

    /// Bytes the caller owns and keeps alive for the source's lifetime (find in files reuses one read buffer per
    /// worker instead of mapping or allocating per file).
    init(borrowing bytes: UnsafeRawBufferPointer) {
        base = bytes.count > 0 ? bytes.baseAddress : nil
        count = bytes.count
        isMapped = false
        path = nil
        ownsMemory = false
    }

    deinit {
        guard let base, ownsMemory else { return }
        if guardSlot >= 0 { ce_mapguard_remove(guardSlot) }
        if isMapped { munmap(UnsafeMutableRawPointer(mutating: base), count) } else { base.deallocate() }
    }
}

/// Append-only add buffer (PLAN 3.2). Bytes never move once written, so a snapshot taken on one thread can
/// read them on another while the owner keeps appending. Appends must come from a single owner.
///
/// In memory for small documents. Large documents use a file-backed buffer (PLAN 3.2, 3.12, 5 large tier): each
/// 4 MB chunk is a shared mapping of the backing file, so appended text is file-backed rather than anonymous
/// memory, survives a crash of the process (it is in the page cache), and hot exit only has to fsync it.
public final class AddBuffer: @unchecked Sendable {
    static let chunkShift = 22                      // 4 MB chunks
    static let chunkSize = 1 << chunkShift
    static let maxChunks = 1 << 14                  // 64 GB of appended text

    private let chunks: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    public private(set) var count = 0
    /// Backing file of a file-backed buffer.
    public let path: String?
    private let fd: Int32

    public init() {
        chunks = .allocate(capacity: Self.maxChunks)
        chunks.initialize(repeating: nil, count: Self.maxChunks)
        path = nil
        fd = -1
    }

    /// A file-backed buffer at `path`. The first `validLength` bytes of an existing file are kept (a restored
    /// hot-exit journal); anything after them is overwritten by later appends. The file is created if missing.
    public init(path: String, validLength: Int = 0) throws(SystemError) {
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SystemError.current }
        var st = stat()
        guard fstat(fd, &st) == 0, Int(st.st_size) >= validLength else {
            let e = errno
            close(fd)
            throw SystemError(code: e == 0 ? EINVAL : e)
        }
        chunks = .allocate(capacity: Self.maxChunks)
        chunks.initialize(repeating: nil, count: Self.maxChunks)
        self.path = path
        self.fd = fd
        for i in 0..<((validLength + Self.chunkSize - 1) >> Self.chunkShift) {
            guard let p = mapChunk(i) else {
                // Fully initialized, so deinit runs after the throw: it closes the file and frees `chunks`.
                let e = SystemError.current
                unmapAll(chunkCount: i)
                for j in 0..<i { chunks[j] = nil }
                throw e
            }
            chunks[i] = p
        }
        count = validLength
    }

    deinit {
        let n = (count + Self.chunkSize - 1) >> Self.chunkShift
        if fd >= 0 {
            unmapAll(chunkCount: n)
            close(fd)
        } else {
            for i in 0..<n { chunks[i]?.deallocate() }
        }
        chunks.deallocate()
    }

    /// Maps chunk `i` of the backing file, growing the file to cover it (sparse on APFS).
    private func mapChunk(_ i: Int) -> UnsafeMutableRawPointer? {
        let end = off_t((i + 1) << Self.chunkShift)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        if st.st_size < end, ftruncate(fd, end) != 0 { return nil }
        let p = mmap(nil, Self.chunkSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, off_t(i << Self.chunkShift))
        guard let p, p != MAP_FAILED else { return nil }
        return p
    }

    private func unmapAll(chunkCount n: Int) {
        for i in 0..<n { if let p = chunks[i] { munmap(p, Self.chunkSize) } }
    }

    /// Pointer to `offset`; the caller guarantees `[offset, offset+length)` lies in one chunk (pieces never span chunks).
    @inline(__always)
    public func pointer(at offset: Int) -> UnsafeRawPointer {
        UnsafeRawPointer(chunks[offset >> Self.chunkShift]!) + (offset & (Self.chunkSize - 1))
    }

    /// Calls `body` with the bytes `range` in contiguous runs (hot-exit journal writes).
    public func forEachRun(in range: Range<Int>, _ body: (UnsafeRawBufferPointer) -> Void) {
        var o = range.lowerBound
        while o < range.upperBound {
            let n = min(range.upperBound - o, Self.chunkSize - (o & (Self.chunkSize - 1)))
            body(UnsafeRawBufferPointer(start: pointer(at: o), count: n))
            o += n
        }
    }

    /// Flushes a file-backed buffer's bytes to disk (fsync). True for in-memory buffers.
    public func sync() -> Bool { fd < 0 || fsync(fd) == 0 }

    /// Appends bytes and returns pieces (each at most `PieceTree.maxPieceLength`, never spanning a chunk).
    public func append(_ bytes: UnsafeRawBufferPointer) -> [Piece] {
        var pieces: [Piece] = []
        var src = 0
        while src < bytes.count {
            let chunk = count >> Self.chunkShift
            precondition(chunk < Self.maxChunks, "add buffer full")
            if chunks[chunk] == nil {
                if fd >= 0 {
                    // Out of disk space or address space: there is no way to keep the text.
                    guard let p = mapChunk(chunk) else { preconditionFailure("add buffer file: \(errno)") }
                    chunks[chunk] = p
                } else {
                    chunks[chunk] = .allocate(byteCount: Self.chunkSize, alignment: 16)
                }
            }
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
