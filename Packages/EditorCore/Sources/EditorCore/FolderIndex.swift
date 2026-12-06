import Darwin
import Synchronization

/// Walks an open folder for the file index (PLAN 3.11): `readdir` with the entry type from the directory itself
/// (no `stat` per file), skipping hidden directories, `.DS_Store`, files with a binary extension, and whatever
/// `.gitignore` files and the user's exclude list exclude. Symbolic links to files are listed; links to
/// directories are not followed (no cycles, no escaping the granted folder).
public struct FolderScanner: Sendable {
    /// Absolute path of the folder, without a trailing `/` (a real path: FSEvents reports real paths).
    public let root: String
    /// The user's exclude list, gitignore syntax, applied from the root.
    public let excludes: IgnoreFile
    public let useGitignore: Bool

    public init(root: String, excludes: [String] = [], useGitignore: Bool = true) {
        var r = root
        while r.count > 1, r.hasSuffix("/") { r.removeLast() }
        self.root = r
        self.excludes = IgnoreFile(lines: excludes)
        self.useGitignore = useGitignore
    }

    /// Extensions of files that are never text (lowercase). Content sniffing happens in find in files instead.
    public static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "ico", "icns", "heic", "webp", "psd", "pdf",
        "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "dmg", "iso", "pkg", "jar", "war",
        "o", "a", "so", "dylib", "dll", "exe", "class", "pyc", "pyo", "wasm", "bin", "dat", "db", "sqlite",
        "mp3", "mp4", "m4a", "m4v", "mov", "avi", "mkv", "wav", "aiff", "flac", "ogg", "webm",
        "ttf", "otf", "woff", "woff2", "eot", "car", "nib", "mlmodel", "xcassets",
    ]

    static func isBinaryName(_ name: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0, name.count - dot - 1 <= 8 else { return false }
        var ext = ""
        for b in name[(dot + 1)...] { ext.unicodeScalars.append(Unicode.Scalar(b >= 65 && b <= 90 ? b + 32 : b)) }
        return binaryExtensions.contains(ext)
    }

    static let dsStore = Array(".DS_Store".utf8)
    static let gitignore = Array(".gitignore".utf8)

    // MARK: Walking

    /// Files under `dir` (relative, "" for the whole folder), or nil if cancelled. `dir` itself is not checked
    /// against the ignore rules; `stack(for:)` gives it its parents' `.gitignore` files.
    public func scan(_ dir: [UInt8] = [], isCancelled: () -> Bool = { false }) -> PathList? {
        var builder = PathList.Builder()
        var pending: [(rel: [UInt8], stack: IgnoreStack)] = [(dir, stack(for: dir))]
        var names: [(name: [UInt8], type: UInt8)] = []
        while let (rel, parentStack) = pending.popLast() {
            if isCancelled() { return nil }
            names.removeAll(keepingCapacity: true)
            guard list(rel, into: &names) else { continue }
            var stack = parentStack
            if useGitignore, names.contains(where: { $0.name == Self.gitignore }),
               let text = readSmallFile(join(rel, Self.gitignore)) {
                stack = stack.adding(IgnoreFile(base: rel.isEmpty ? [] : rel + [UInt8(ascii: "/")], text: text))
            }
            for (name, type) in names {
                var path = rel
                if !path.isEmpty { path.append(UInt8(ascii: "/")) }
                let nameStart = path.count
                path.append(contentsOf: name)
                var isDir = type == UInt8(DT_DIR)
                if type == UInt8(DT_UNKNOWN) || type == UInt8(DT_LNK) {
                    var st = stat()
                    let followed = type == UInt8(DT_LNK) ? stat(absolute(path), &st) : lstat(absolute(path), &st)
                    guard followed == 0 else { continue }
                    let fmt = st.st_mode & S_IFMT
                    if fmt == S_IFDIR { if type == UInt8(DT_LNK) { continue }; isDir = true }
                    else if fmt != S_IFREG { continue }
                } else if !isDir && type != UInt8(DT_REG) {
                    continue
                }
                let keep = path.withUnsafeBufferPointer { p in
                    isIncluded(UnsafeBufferPointer(rebasing: p[nameStart...]), isDirectory: isDir)
                        && !stack.isIgnored(p, nameStart: nameStart, isDirectory: isDir)
                }
                guard keep else { continue }
                if isDir { pending.append((path, stack)) } else { builder.append(path) }
            }
        }
        return builder.finish()
    }

    /// Hidden directories, `.DS_Store`, binary extensions and the user's excludes are left out.
    func isIncluded(_ name: UnsafeBufferPointer<UInt8>, isDirectory: Bool) -> Bool {
        guard let first = name.first else { return false }
        if isDirectory { return first != UInt8(ascii: ".") }
        if name.elementsEqual(Self.dsStore) { return false }
        return !Self.isBinaryName(name)
    }

    /// The ignore files that apply to the entries of `dir` from above it: the user's excludes, then every
    /// `.gitignore` from the root down to `dir`'s parent (the walk reads `dir`'s own).
    public func stack(for dir: [UInt8]) -> IgnoreStack {
        var s = IgnoreStack([excludes])
        guard useGitignore, !dir.isEmpty else { return s }
        var prefixes: [[UInt8]] = [[]]
        var acc: [UInt8] = []
        let comps = dir.split(separator: UInt8(ascii: "/"))
        for comp in comps.dropLast() {
            acc += acc.isEmpty ? Array(comp) : [UInt8(ascii: "/")] + Array(comp)
            prefixes.append(acc)
        }
        for p in prefixes {
            if let text = readSmallFile(join(p, Self.gitignore)) {
                s = s.adding(IgnoreFile(base: p.isEmpty ? [] : p + [UInt8(ascii: "/")], text: text))
            }
        }
        return s
    }

    /// Whether a single path (from a file-system event) belongs in the index: no hidden or excluded directory
    /// on the way, and the file itself included. `cache` holds directories already resolved (one event batch).
    public func shouldIndex(_ path: [UInt8], isDirectory: Bool, cache: inout [[UInt8]: IgnoreStack?]) -> Bool {
        guard !path.isEmpty, path.first != UInt8(ascii: "/"), path.last != UInt8(ascii: "/") else { return false }
        let slash = path.lastIndex(of: UInt8(ascii: "/"))
        let dir = slash.map { Array(path[..<$0]) } ?? []
        guard let stack = childStack(dir, cache: &cache) else { return false }
        let nameStart = slash.map { $0 + 1 } ?? 0
        return path.withUnsafeBufferPointer { b in
            isIncluded(UnsafeBufferPointer(rebasing: b[nameStart...]), isDirectory: isDirectory)
                && !stack.isIgnored(b, nameStart: nameStart, isDirectory: isDirectory)
        }
    }

    public func shouldIndex(_ path: [UInt8], isDirectory: Bool) -> Bool {
        var cache: [[UInt8]: IgnoreStack?] = [:]
        return shouldIndex(path, isDirectory: isDirectory, cache: &cache)
    }

    /// The rules for the entries of `dir` (its parents' and its own `.gitignore`), or nil if `dir` itself is
    /// excluded.
    private func childStack(_ dir: [UInt8], cache: inout [[UInt8]: IgnoreStack?]) -> IgnoreStack? {
        if let hit = cache[dir] { return hit }
        var result: IgnoreStack?
        if dir.isEmpty {
            result = IgnoreStack([excludes])
        } else if shouldIndex(dir, isDirectory: true, cache: &cache) {
            let slash = dir.lastIndex(of: UInt8(ascii: "/"))
            result = childStack(slash.map { Array(dir[..<$0]) } ?? [], cache: &cache)
        }
        if var s = result, useGitignore, let text = readSmallFile(join(dir, Self.gitignore)) {
            s = s.adding(IgnoreFile(base: dir.isEmpty ? [] : dir + [UInt8(ascii: "/")], text: text))
            result = s
        }
        cache[dir] = .some(result)
        return result
    }

    // MARK: File system

    public func absolute(_ rel: [UInt8]) -> String {
        rel.isEmpty ? root : root + "/" + String(decoding: rel, as: UTF8.self)
    }

    private func join(_ dir: [UInt8], _ name: [UInt8]) -> [UInt8] {
        dir.isEmpty ? name : dir + [UInt8(ascii: "/")] + name
    }

    /// Entry names and `d_type`s of directory `rel`, without `.` and `..`.
    private func list(_ rel: [UInt8], into out: inout [(name: [UInt8], type: UInt8)]) -> Bool {
        guard let d = opendir(absolute(rel)) else { return false }
        defer { closedir(d) }
        while let e = readdir(d) {
            let n = Int(e.pointee.d_namlen)
            let type = e.pointee.d_type
            let name: [UInt8] = withUnsafeBytes(of: &e.pointee.d_name) { Array($0.prefix(n)) }
            if name == [46] || name == [46, 46] { continue }
            out.append((name, type))
        }
        return true
    }

    /// Contents of a file up to 1 MB (ignore files), or nil.
    private func readSmallFile(_ rel: [UInt8]) -> [UInt8]? {
        let fd = open(absolute(rel), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        var out = [UInt8](repeating: 0, count: min(Int(st.st_size), 1 << 20))
        let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n >= 0 else { return nil }
        out.removeSubrange(n...)
        return out
    }
}

/// The file index of an open folder (PLAN 3.11): built by one walk in the background, then kept current from
/// file-system events (FSEvents in the app). Feeds quick-open and find in files. Thread-safe; readers take a
/// `snapshot`.
public final class FolderIndex: Sendable {
    public let scanner: FolderScanner
    private let state = Mutex(PathList())
    private let built = Atomic<Bool>(false)

    public init(scanner: FolderScanner) { self.scanner = scanner }

    public var snapshot: PathList { state.withLock { $0 } }
    public var isBuilt: Bool { built.load(ordering: .acquiring) }

    /// Walks the whole folder and replaces the index. False if cancelled.
    @discardableResult
    public func build(isCancelled: () -> Bool = { false }) -> Bool {
        guard let list = scanner.scan(isCancelled: isCancelled) else { return false }
        state.withLock { $0 = list }
        built.store(true, ordering: .releasing)
        return true
    }

    /// One reported change, relative to the root ("" is the root itself).
    public struct Change: Sendable, Equatable {
        public var path: [UInt8]
        /// The path may be a directory whose contents changed wholesale (created, renamed in, or the event
        /// stream lost detail): rescan it if it is a directory.
        public var rescan: Bool
        public init(path: [UInt8], rescan: Bool) {
            self.path = path
            self.rescan = rescan
        }
        public init(_ path: String, rescan: Bool = false) { self.init(path: Array(path.utf8), rescan: rescan) }
    }

    /// Applies changes by looking at the file system now (events only say where to look). A changed
    /// `.gitignore`, or a rescan of the root, rebuilds everything. Returns whether the index changed.
    @discardableResult
    public func apply(_ changes: [Change]) -> Bool {
        if changes.contains(where: { $0.path.isEmpty && $0.rescan }) || changes.contains(where: { isIgnoreFile($0.path) }) {
            let before = snapshot
            build()
            return !Self.same(before, snapshot)
        }
        var changed = false
        var cache: [[UInt8]: IgnoreStack?] = [:]
        for c in changes where !c.path.isEmpty {
            var st = stat()
            let exists = lstat(scanner.absolute(c.path), &st) == 0
            let fmt = st.st_mode & S_IFMT
            if exists && fmt == S_IFDIR {
                // A file replaced by a directory of the same name.
                let removedFile = state.withLock { $0.remove(c.path) }
                changed = changed || removedFile
                guard c.rescan else { continue }
                let sub = scanner.shouldIndex(c.path, isDirectory: true, cache: &cache) ? scanner.scan(c.path) : PathList()
                guard let sub else { continue }
                state.withLock { list in
                    let r = list.range(under: c.path)
                    if r.count != sub.count || !Self.sameRange(list, r, sub) {
                        list.replaceAll(under: c.path, with: sub)
                        changed = true
                    }
                }
            } else if exists && (fmt == S_IFREG || fmt == S_IFLNK) {
                var keep = scanner.shouldIndex(c.path, isDirectory: false, cache: &cache)
                if keep, fmt == S_IFLNK {
                    var t = stat()
                    keep = stat(scanner.absolute(c.path), &t) == 0 && (t.st_mode & S_IFMT) == S_IFREG
                }
                let did = state.withLock { list in
                    let file = keep ? list.insert(c.path) : list.remove(c.path)
                    return list.removeAll(under: c.path) > 0 || file      // a directory replaced by a file
                }
                changed = changed || did
            } else {
                let did = state.withLock { list in list.remove(c.path) || list.removeAll(under: c.path) > 0 }
                changed = changed || did
            }
        }
        return changed
    }

    private func isIgnoreFile(_ path: [UInt8]) -> Bool {
        scanner.useGitignore && (path == FolderScanner.gitignore || path.reversed().starts(with: ([47] + FolderScanner.gitignore).reversed()))
    }

    private static func same(_ a: PathList, _ b: PathList) -> Bool { a.count == b.count && sameRange(a, 0..<a.count, b) }

    private static func sameRange(_ a: PathList, _ r: Range<Int>, _ b: PathList) -> Bool {
        guard r.count == b.count else { return false }
        for (k, i) in r.enumerated() where a.bytes(i) != b.bytes(k) { return false }
        return true
    }
}
