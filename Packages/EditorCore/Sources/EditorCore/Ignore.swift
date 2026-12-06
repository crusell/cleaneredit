/// `.gitignore` patterns (PLAN 3.11): `*`, `?`, `[…]`, `**`, `!` negation, trailing `/` for directories, a
/// leading or inner `/` anchors the pattern to the file's directory. The last matching pattern wins; files
/// deeper in the tree are checked against their own and every parent directory's `.gitignore`, deepest last.
/// Not supported: escaped trailing spaces (`\ `). Git's rule that a file cannot be re-included when its parent
/// directory is excluded holds by construction: excluded directories are never entered.
public struct IgnorePattern: Sendable, Equatable {
    public let glob: [UInt8]
    public let negated: Bool
    public let directoryOnly: Bool
    /// Matched against the path relative to the ignore file's directory; else against the last component.
    public let anchored: Bool

    /// Parses one line; nil for blanks and comments.
    public init?(line: some Collection<UInt8>) {
        var s = Array(line)
        while let l = s.last, l == 13 || l == 32 || l == 9 { s.removeLast() }       // CR, trailing blanks
        guard !s.isEmpty, s[0] != UInt8(ascii: "#") else { return nil }
        var neg = false
        if s[0] == UInt8(ascii: "!") { neg = true; s.removeFirst() }
        else if s.starts(with: [92, 33]) || s.starts(with: [92, 35]) { s.removeFirst() }    // \! \#
        var dirOnly = false
        if s.last == UInt8(ascii: "/") { dirOnly = true; s.removeLast() }
        guard !s.isEmpty else { return nil }
        var anchored = s.contains(UInt8(ascii: "/"))
        if s.first == UInt8(ascii: "/") { s.removeFirst(); anchored = true }
        // "**/x" matches x at any depth: the same as an unanchored "x" when x has no other slash.
        if s.starts(with: Array("**/".utf8)), !s.dropFirst(3).contains(UInt8(ascii: "/")) {
            s.removeFirst(3)
            anchored = false
        }
        guard !s.isEmpty else { return nil }
        glob = s
        negated = neg
        directoryOnly = dirOnly
        self.anchored = anchored
    }

    /// Whether the pattern matches `path` (relative to the ignore file's directory) whose last component starts
    /// at `nameStart`.
    func matches(_ path: UnsafeBufferPointer<UInt8>, nameStart: Int, isDirectory: Bool) -> Bool {
        if directoryOnly && !isDirectory { return false }
        return glob.withUnsafeBufferPointer { g in
            anchored ? Glob.match(g[...], path[...]) : Glob.match(g[...], path[nameStart...])
        }
    }
}

/// The patterns of one ignore file, scoped to the directory holding it.
public struct IgnoreFile: Sendable {
    /// Relative directory, with a trailing `/` unless it is the root ("").
    public let base: [UInt8]
    public let patterns: [IgnorePattern]

    public init(base: [UInt8], patterns: [IgnorePattern]) {
        self.base = base
        self.patterns = patterns
    }

    public init(base: [UInt8], text: some Collection<UInt8>) {
        var ps: [IgnorePattern] = []
        for line in text.split(separator: 10, omittingEmptySubsequences: true) {
            if let p = IgnorePattern(line: line) { ps.append(p) }
        }
        self.init(base: base, patterns: ps)
    }

    /// Lines of patterns (a user exclude list).
    public init(base: [UInt8] = [], lines: [String]) {
        self.init(base: base, patterns: lines.compactMap { IgnorePattern(line: Array($0.utf8)) })
    }

    /// True, false, or nil when no pattern matches. `path` is relative to the folder root.
    func decision(_ path: UnsafeBufferPointer<UInt8>, nameStart: Int, isDirectory: Bool) -> Bool? {
        guard path.count > base.count, base.isEmpty || path.starts(with: base) else { return nil }
        let rel = UnsafeBufferPointer(rebasing: path[base.count...])
        let ns = nameStart - base.count
        for p in patterns.reversed() where p.matches(rel, nameStart: ns, isDirectory: isDirectory) {
            return !p.negated
        }
        return nil
    }
}

/// The ignore files that apply to one directory during a walk (root first).
public struct IgnoreStack: Sendable {
    public private(set) var files: [IgnoreFile]

    public init(_ files: [IgnoreFile] = []) { self.files = files.filter { !$0.patterns.isEmpty } }

    public func adding(_ f: IgnoreFile) -> IgnoreStack {
        f.patterns.isEmpty ? self : IgnoreStack(files + [f])
    }

    public func isIgnored(_ path: UnsafeBufferPointer<UInt8>, nameStart: Int, isDirectory: Bool) -> Bool {
        for f in files.reversed() {
            if let d = f.decision(path, nameStart: nameStart, isDirectory: isDirectory) { return d }
        }
        return false
    }

    public func isIgnored(_ path: String, isDirectory: Bool) -> Bool {
        let bytes = Array(path.utf8)
        let ns = (bytes.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1
        return bytes.withUnsafeBufferPointer { isIgnored($0, nameStart: ns, isDirectory: isDirectory) }
    }
}

/// Glob matching on bytes: `*` and `?` stop at `/`, `**` crosses it, `[…]` classes with ranges and `!`/`^`.
enum Glob {
    static func match(_ p: Slice<UnsafeBufferPointer<UInt8>>, _ s: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        var pi = p.startIndex, si = s.startIndex
        // Backtracking point for the last single `*`.
        var starP = -1, starS = -1
        while si < s.endIndex {
            if pi < p.endIndex {
                let c = p[pi]
                if c == UInt8(ascii: "*") {
                    if pi + 1 < p.endIndex, p[pi + 1] == UInt8(ascii: "*") {
                        return doubleStar(p, pi, s, si)
                    }
                    starP = pi; starS = si
                    pi += 1
                    continue
                }
                if c == UInt8(ascii: "?") {
                    if s[si] != UInt8(ascii: "/") { pi += 1; si += 1; continue }
                } else if c == UInt8(ascii: "[") {
                    if let (ok, next) = matchClass(p, pi, s[si]), ok, s[si] != UInt8(ascii: "/") {
                        pi = next; si += 1; continue
                    }
                } else {
                    var lit = c
                    var adv = 1
                    if c == 92, pi + 1 < p.endIndex { lit = p[pi + 1]; adv = 2 }       // backslash escape
                    if lit == s[si] { pi += adv; si += 1; continue }
                }
            }
            // Mismatch: let the last `*` take one more byte, unless that byte is `/`.
            guard starP >= 0, s[starS] != UInt8(ascii: "/") else { return false }
            starS += 1
            si = starS
            pi = starP + 1
        }
        while pi < p.endIndex, p[pi] == UInt8(ascii: "*") { pi += 1 }
        return pi == p.endIndex
    }

    /// `**` at `pi`: `**/` matches zero or more directories, a trailing `**` everything, otherwise like `*` that
    /// crosses `/`.
    private static func doubleStar(_ p: Slice<UnsafeBufferPointer<UInt8>>, _ pi: Int,
                                   _ s: Slice<UnsafeBufferPointer<UInt8>>, _ si: Int) -> Bool {
        var rest = pi + 2
        while rest < p.endIndex, p[rest] == UInt8(ascii: "*") { rest += 1 }
        if rest == p.endIndex { return true }
        let slash = p[rest] == UInt8(ascii: "/")
        let after = slash ? rest + 1 : rest
        let tail = p[after...]
        // Try the rest at every position that starts a component (with `**/`) or at every position.
        var k = si
        while k <= s.endIndex {
            if !slash || k == si || s[k - 1] == UInt8(ascii: "/") {
                if match(tail, s[k...]) { return true }
            }
            if k == s.endIndex { break }
            k += 1
        }
        return false
    }

    /// Matches `b` against the class starting at `p[pi]` (`[`); returns the result and the index after `]`, or
    /// nil if the class is unterminated (then `[` is a literal that did not match).
    private static func matchClass(_ p: Slice<UnsafeBufferPointer<UInt8>>, _ pi: Int, _ b: UInt8) -> (Bool, Int)? {
        var i = pi + 1
        var negate = false
        if i < p.endIndex, p[i] == UInt8(ascii: "!") || p[i] == UInt8(ascii: "^") { negate = true; i += 1 }
        var ok = false
        var first = true
        while i < p.endIndex {
            var c = p[i]
            if c == UInt8(ascii: "]") && !first { return (ok != negate, i + 1) }
            first = false
            if c == 92, i + 1 < p.endIndex { i += 1; c = p[i] }
            if i + 2 < p.endIndex, p[i + 1] == UInt8(ascii: "-"), p[i + 2] != UInt8(ascii: "]") {
                if c <= b && b <= p[i + 2] { ok = true }
                i += 3
            } else {
                if c == b { ok = true }
                i += 1
            }
        }
        return nil
    }
}
