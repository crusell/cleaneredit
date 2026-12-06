import Darwin

/// FNV-1a, 64 bit: manifest checksums and fingerprint samples. Not cryptographic; it detects corruption and change.
public struct FNV1a: Sendable {
    public private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325

    public init() {}

    public mutating func add(_ bytes: UnsafeRawBufferPointer) {
        var h = value
        for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
        value = h
    }

    public mutating func add(_ bytes: some Sequence<UInt8>) {
        var h = value
        for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
        value = h
    }

    public static func hash(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var h = FNV1a()
        h.add(bytes)
        return h.value
    }
}

/// Identity of a file's contents on disk (PLAN 5 Stored: size, mtime, sampled hashes). Cheap: one stat and up
/// to three 4 KB reads (start, middle, end), so it can run for every restored tab.
public struct FileFingerprint: Codable, Equatable, Sendable {
    public var size: Int64
    public var mtimeSec: Int64
    public var mtimeNsec: Int64
    public var sampleHash: UInt64

    public static let sampleBytes = 4096

    public init(size: Int64, mtimeSec: Int64, mtimeNsec: Int64, sampleHash: UInt64) {
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.sampleHash = sampleHash
    }

    /// Nil if the file cannot be opened (missing, no access).
    public init?(path: String) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let size = Int(st.st_size)
        let n = Self.sampleBytes
        var offsets = [0]
        if size > n { offsets.append(size / 2 - n / 2); offsets.append(size - n) }
        var h = FNV1a()
        var buf = [UInt8](repeating: 0, count: n)
        for o in offsets {
            let got = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, min(n, size - o), off_t(o)) }
            guard got >= 0 else { return nil }
            h.add(buf[0..<got])
        }
        self.init(size: Int64(size), mtimeSec: Int64(st.st_mtimespec.tv_sec), mtimeNsec: Int64(st.st_mtimespec.tv_nsec),
                  sampleHash: h.value)
    }
}
