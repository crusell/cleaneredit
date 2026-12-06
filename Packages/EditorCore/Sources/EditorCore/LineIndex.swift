import Darwin

/// Newline counts per 64 KB chunk of an original file (PLAN 3.3). Chunks match the piece size, so the counts
/// drop straight into the piece tree. 1 GB gives 16k entries (64 KB of memory).
public enum LineIndex {
    public static let chunkSize = PieceTree.maxPieceLength

    public static func chunkCount(_ src: ByteSource) -> Int { (src.count + chunkSize - 1) / chunkSize }

    /// Counts for chunks in `range`, on the calling thread.
    public static func chunkCounts(_ src: ByteSource, range: Range<Int>) -> [UInt32] {
        guard let base = src.base else { return [] }
        return range.map { i in
            let off = i * chunkSize
            return UInt32(countNewlines(base + off, min(chunkSize, src.count - off)))
        }
    }

    /// Counts for chunks in `range`, read with `pread` from `fd` into a reused buffer. On a file whose pages are
    /// not cached (a fresh APFS clone has its own, empty page cache) this is ~2.5x faster than faulting in the
    /// mapping, and it leaves the pages cached for the mapping afterwards (Phase 0 measurement).
    static func chunkCounts(fd: Int32, size: Int, range: Range<Int>) -> [UInt32]? {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunkSize * 16, alignment: 16)
        defer { buf.deallocate() }
        var out: [UInt32] = []
        out.reserveCapacity(range.count)
        var i = range.lowerBound
        while i < range.upperBound {
            if Task.isCancelled { return out + [UInt32](repeating: 0, count: range.upperBound - i) }
            let k = min(16, range.upperBound - i)               // read up to 16 chunks (1 MB) at once
            let off = i * chunkSize
            let want = min(k * chunkSize, size - off)
            var got = 0
            while got < want {
                let r = pread(fd, buf + got, want - got, off_t(off + got))
                if r <= 0 { return nil }
                got += r
            }
            for j in 0..<k {
                let lo = j * chunkSize
                out.append(UInt32(countNewlines(buf + lo, min(chunkSize, want - lo))))
            }
            i += k
        }
        return out
    }

    /// Counts per 64 KB chunk of a file whose bytes are `tree`'s text (the file was just saved from `tree`), taken
    /// from the tree's newline counts instead of rescanning: about 2 lookups per chunk. Nil if `tree`'s counts
    /// are not known yet.
    public static func chunkCounts(sameTextAs tree: PieceTree) -> [UInt32]? {
        guard tree.newlinesKnown else { return nil }
        let n = (tree.byteCount + chunkSize - 1) / chunkSize
        var out: [UInt32] = []
        out.reserveCapacity(n)
        var before = 0
        for i in 0..<n {
            let after = tree.newlines(before: min(tree.byteCount, (i + 1) * chunkSize))
            out.append(UInt32(after - before))
            before = after
        }
        return out
    }

    /// Counts for the whole file, scanned in parallel on a bounded task group at utility priority.
    /// File-backed sources are read with `pread`; the mapping is the fallback. Returns early (with partial counts
    /// the caller must ignore) when the task is cancelled.
    public static func build(_ src: ByteSource, workers: Int = ProcessInfoLite.activeCores) async -> [UInt32] {
        let n = chunkCount(src)
        guard n > 0 else { return [] }
        let parts = max(1, min(workers, n))
        let per = (n + parts - 1) / parts
        let fd = src.isMapped ? (src.path.map { open($0, O_RDONLY | O_CLOEXEC) } ?? -1) : -1
        defer { if fd >= 0 { close(fd) } }
        return await withTaskGroup(of: (Int, [UInt32]).self, returning: [UInt32].self) { group in
            for p in 0..<parts where p * per < n {
                let r = (p * per)..<min(n, (p + 1) * per)
                group.addTask(priority: .utility) {
                    // The file could have changed size since it was mapped; then fall back to the mapping.
                    if fd >= 0, let c = chunkCounts(fd: fd, size: src.count, range: r) { return (p, c) }
                    return (p, chunkCounts(src, range: r))
                }
            }
            var results = [[UInt32]](repeating: [], count: parts)
            for await (p, counts) in group { results[p] = counts }
            return results.flatMap { $0 }
        }
    }
}

public enum ProcessInfoLite {
    public static var activeCores: Int {
        var n: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.activecpu", &n, &size, nil, 0) == 0 ? Int(n) : 4
    }
}
