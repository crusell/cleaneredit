import CPCRE2

/// PCRE2 regex over UTF-8 bytes (PLAN 3.8), JIT-compiled when possible with interpreter fallback.
/// Match, depth (JIT stack) and heap limits bound runaway patterns; hitting one throws `.tooExpensive` instead
/// of hanging. Compiled once, matched through per-thread `PCRE2Matcher`s.
public final class PCRE2Regex: @unchecked Sendable {
    public enum Error: Swift.Error, Equatable {
        case compile(message: String, offset: Int)
        case tooExpensive
        case matchFailed(code: Int32)
    }

    public struct Options: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let caseInsensitive = Options(rawValue: PCRE2_CASELESS)
        public static let multiline = Options(rawValue: PCRE2_MULTILINE)
        public static let dotAll = Options(rawValue: PCRE2_DOTALL)
    }

    let code: OpaquePointer
    /// True when the pattern runs JIT-compiled (complete and partial-hard modes).
    public let isJIT: Bool
    /// Number of capture groups.
    public let captureCount: Int
    /// Longest lookbehind in bytes (a bound: characters times 4), so a window can start that far before its first
    /// match position.
    public let lookbehindBytes: Int
    let matchLimit: UInt32
    let depthLimit: UInt32
    let heapLimitKB: UInt32

    /// Whether this PCRE2 build includes JIT support.
    public static var jitAvailable: Bool {
        var v: UInt32 = 0
        return pcre2_config_8(UInt32(PCRE2_CONFIG_JIT), &v) >= 0 && v == 1
    }

    /// `^`/`$` match at line boundaries in editor searches; CR, LF and CRLF all end lines.
    public init(_ pattern: String, options: Options = [], matchLimit: UInt32 = 10_000_000,
                depthLimit: UInt32 = 1_000_000, heapLimitKB: UInt32 = 64 << 10) throws(Error) {
        var err: Int32 = 0
        var errOffset = 0
        let utf8 = Array(pattern.utf8)
        // Invalid UTF-8 in the subject must not fail the search, hence MATCH_INVALID_UTF.
        let flags = options.rawValue | UInt32(PCRE2_UTF) | UInt32(PCRE2_MATCH_INVALID_UTF) | UInt32(PCRE2_UCP)
        let cc = pcre2_compile_context_create_8(nil)
        defer { pcre2_compile_context_free_8(cc) }
        pcre2_set_newline_8(cc, UInt32(PCRE2_NEWLINE_ANYCRLF))
        guard let code = utf8.withUnsafeBufferPointer({
            pcre2_compile_8($0.baseAddress, $0.count, flags, &err, &errOffset, cc)
        }) else {
            var buf = [UInt8](repeating: 0, count: 256)
            let n = pcre2_get_error_message_8(err, &buf, buf.count)
            throw .compile(message: String(decoding: buf.prefix(max(0, Int(n))), as: UTF8.self), offset: errOffset)
        }
        self.code = code
        isJIT = pcre2_jit_compile_8(code, UInt32(PCRE2_JIT_COMPLETE) | UInt32(PCRE2_JIT_PARTIAL_HARD)) == 0
        var n: UInt32 = 0
        pcre2_pattern_info_8(code, UInt32(PCRE2_INFO_CAPTURECOUNT), &n)
        captureCount = Int(n)
        var lb: UInt32 = 0
        pcre2_pattern_info_8(code, UInt32(PCRE2_INFO_MAXLOOKBEHIND), &lb)
        lookbehindBytes = Int(lb) * 4
        self.matchLimit = matchLimit
        self.depthLimit = depthLimit
        self.heapLimitKB = heapLimitKB
    }

    deinit { pcre2_code_free_8(code) }

    /// A matcher for one thread. `matchLimit` overrides the pattern's (interactive highlighting uses a low one).
    public func makeMatcher(matchLimit: UInt32? = nil) -> PCRE2Matcher {
        PCRE2Matcher(self, matchLimit: matchLimit ?? self.matchLimit)
    }

    /// First match at or after `start` in `subject`, as a byte range.
    public func firstMatch(in subject: UnsafeRawBufferPointer, from start: Int = 0) throws(Error) -> Range<Int>? {
        if case .match(let r) = try makeMatcher().match(subject, from: start) { return r }
        return nil
    }

    /// Number of non-overlapping matches in `subject`.
    public func countMatches(in subject: UnsafeRawBufferPointer) throws(Error) -> Int {
        let m = makeMatcher()
        var n = 0
        var pos = 0
        var afterEmpty = false
        while pos <= subject.count {
            // After an empty match, first look for a non-empty match at the same position (as pcre2demo does).
            let options = afterEmpty ? PCRE2Matcher.notEmptyAtStartAnchored : 0
            if case .match(let r) = try m.match(subject, from: pos, options: options) {
                n += 1
                pos = r.upperBound
                afterEmpty = r.isEmpty
            } else if afterEmpty {
                pos = PCRE2Matcher.advance(subject, pos)
                afterEmpty = false
            } else {
                break
            }
        }
        return n
    }
}

/// Match state for one thread: match data, a match context with the limits, and a JIT stack.
public final class PCRE2Matcher {
    public enum Result: Equatable {
        case match(Range<Int>)
        /// The subject ended inside a possible match starting here (partial-hard mode): more text is needed.
        case partial(start: Int)
        case none
    }

    public let regex: PCRE2Regex
    private let md: OpaquePointer
    private let context: OpaquePointer
    private let jitStack: OpaquePointer?

    static let notEmptyAtStartAnchored = UInt32(PCRE2_NOTEMPTY_ATSTART) | PCRE2_ANCHORED
    static let partialHard = UInt32(PCRE2_PARTIAL_HARD)

    init(_ regex: PCRE2Regex, matchLimit: UInt32) {
        self.regex = regex
        md = pcre2_match_data_create_from_pattern_8(regex.code, nil)
        context = pcre2_match_context_create_8(nil)
        pcre2_set_match_limit_8(context, matchLimit)
        pcre2_set_depth_limit_8(context, regex.depthLimit)
        pcre2_set_heap_limit_8(context, regex.heapLimitKB)
        // The JIT stack bounds recursion of JIT-compiled patterns (the depth limit applies to the interpreter).
        jitStack = regex.isJIT ? pcre2_jit_stack_create_8(32 << 10, 1 << 20, nil) : nil
        if let jitStack { pcre2_jit_stack_assign_8(context, nil, UnsafeMutableRawPointer(jitStack)) }
    }

    deinit {
        if let jitStack { pcre2_jit_stack_free_8(jitStack) }
        pcre2_match_context_free_8(context)
        pcre2_match_data_free_8(md)
    }

    /// Leftmost match at or after `start` in `subject`.
    public func match(_ subject: UnsafeRawBufferPointer, from start: Int, options: UInt32 = 0) throws(PCRE2Regex.Error) -> Result {
        let base = subject.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(bitPattern: 1)!
        // pcre2_match uses the JIT code automatically when it exists.
        let rc = pcre2_match_8(regex.code, base, subject.count, start, options, md, context)
        if rc == PCRE2_ERROR_NOMATCH { return .none }
        let ov = pcre2_get_ovector_pointer_8(md)!
        if rc == PCRE2_ERROR_PARTIAL { return .partial(start: ov[0]) }
        if rc == PCRE2_ERROR_MATCHLIMIT || rc == PCRE2_ERROR_DEPTHLIMIT || rc == PCRE2_ERROR_JIT_STACKLIMIT
            || rc == PCRE2_ERROR_HEAPLIMIT || rc == PCRE2_ERROR_NOMEMORY { throw .tooExpensive }
        guard rc > 0 else { throw .matchFailed(code: rc) }
        return .match(ov[0]..<ov[1])
    }

    /// Group `i` of the last match, subject-relative; nil if it did not participate.
    public func group(_ i: Int) -> Range<Int>? {
        guard i <= regex.captureCount else { return nil }
        let ov = pcre2_get_ovector_pointer_8(md)!
        let a = ov[2 * i], b = ov[2 * i + 1]
        return a < 0 || b < 0 ? nil : a..<b   // PCRE2_UNSET is ~(size_t)0, -1 as Int
    }

    /// The position after the character at `pos` (CR LF counts as one), for stepping over an empty match.
    static func advance(_ subject: UnsafeRawBufferPointer, _ pos: Int) -> Int {
        guard pos < subject.count else { return pos + 1 }
        if subject[pos] == 13, pos + 1 < subject.count, subject[pos + 1] == 10 { return pos + 2 }
        var p = pos + 1
        while p < subject.count, UTF8Util.isContinuation(subject[p]) { p += 1 }
        return p
    }
}

/// A replacement string (PLAN 3.8, Sublime-style): `$0`–`$99`, `${n}` and `\1`–`\9` insert groups, `$$` a dollar
/// sign, `\n`, `\t` and `\\` a newline, tab and backslash. In literal mode the text is used as is.
public struct ReplacementTemplate: Sendable, Equatable {
    enum Part: Sendable, Equatable {
        case text([UInt8])
        case group(Int)
    }

    let parts: [Part]

    /// The constant bytes when the template uses no groups.
    public var constant: [UInt8]? {
        if parts.isEmpty { return [] }
        if parts.count == 1, case .text(let t) = parts[0] { return t }
        return nil
    }

    public init(literal: String) { parts = literal.isEmpty ? [] : [.text(Array(literal.utf8))] }

    public init(regex template: String) {
        let b = Array(template.utf8)
        var parts: [Part] = []
        var text: [UInt8] = []
        func flush() { if !text.isEmpty { parts.append(.text(text)); text = [] } }
        func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
        var i = 0
        while i < b.count {
            let c = b[i]
            if c == 36, i + 1 < b.count {                                       // $
                let d = b[i + 1]
                if d == 36 { text.append(36); i += 2; continue }
                if isDigit(d) {
                    var n = Int(d - 48), j = i + 2
                    if j < b.count, isDigit(b[j]) { n = n * 10 + Int(b[j] - 48); j += 1 }
                    flush(); parts.append(.group(n)); i = j; continue
                }
                if d == 123, let close = b[(i + 2)...].firstIndex(of: 125), close > i + 2,
                   b[(i + 2)..<close].allSatisfy(isDigit), let n = Int(String(decoding: b[(i + 2)..<close], as: UTF8.self)) {
                    flush(); parts.append(.group(n)); i = close + 1; continue
                }
            } else if c == 92, i + 1 < b.count {                                // backslash
                let d = b[i + 1]
                switch d {
                case 110: text.append(10); i += 2; continue                    // \n
                case 116: text.append(9); i += 2; continue                     // \t
                case 92: text.append(92); i += 2; continue
                case 49...57: flush(); parts.append(.group(Int(d - 48))); i += 2; continue
                default: break
                }
            }
            text.append(c)
            i += 1
        }
        flush()
        self.parts = parts
    }

    /// Appends the replacement for the last match of `matcher` in `subject` to `out`.
    func expand(into out: inout [UInt8], subject: UnsafeRawBufferPointer, matcher: PCRE2Matcher?) {
        expand(subject: subject, matcher: matcher) { out.append(contentsOf: $0) }
    }

    /// The replacement for the last match of `matcher` in `subject`, as pieces in order.
    func expand(subject: UnsafeRawBufferPointer, matcher: PCRE2Matcher?, _ emit: (UnsafeRawBufferPointer) -> Void) {
        for p in parts {
            switch p {
            case .text(let t): t.withUnsafeBytes(emit)
            case .group(let i):
                if let r = matcher?.group(i) { emit(UnsafeRawBufferPointer(rebasing: subject[r])) }
            }
        }
    }
}
