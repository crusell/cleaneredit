import CPCRE2

/// PCRE2 regex over UTF-8 bytes (PLAN 3.8), JIT-compiled when possible with interpreter fallback.
/// Match limits bound runaway patterns; hitting one throws `.tooExpensive` instead of hanging.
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

    private let code: OpaquePointer
    private let matchContext: OpaquePointer
    /// True when the pattern runs JIT-compiled.
    public let isJIT: Bool

    /// Whether this PCRE2 build includes JIT support.
    public static var jitAvailable: Bool {
        var v: UInt32 = 0
        return pcre2_config_8(UInt32(PCRE2_CONFIG_JIT), &v) >= 0 && v == 1
    }

    public init(_ pattern: String, options: Options = [], matchLimit: UInt32 = 10_000_000,
                depthLimit: UInt32 = 1_000_000) throws(Error) {
        var err: Int32 = 0
        var errOffset = 0
        let utf8 = Array(pattern.utf8)
        // Invalid UTF-8 in the subject must not fail the search, hence MATCH_INVALID_UTF.
        let flags = options.rawValue | UInt32(PCRE2_UTF) | UInt32(PCRE2_MATCH_INVALID_UTF) | UInt32(PCRE2_UCP)
        guard let code = utf8.withUnsafeBufferPointer({
            pcre2_compile_8($0.baseAddress, $0.count, flags, &err, &errOffset, nil)
        }) else {
            var buf = [UInt8](repeating: 0, count: 256)
            let n = pcre2_get_error_message_8(err, &buf, buf.count)
            throw .compile(message: String(decoding: buf.prefix(max(0, Int(n))), as: UTF8.self), offset: errOffset)
        }
        self.code = code
        isJIT = pcre2_jit_compile_8(code, UInt32(PCRE2_JIT_COMPLETE)) == 0
        matchContext = pcre2_match_context_create_8(nil)
        pcre2_set_match_limit_8(matchContext, matchLimit)
        pcre2_set_depth_limit_8(matchContext, depthLimit)
    }

    deinit {
        pcre2_match_context_free_8(matchContext)
        pcre2_code_free_8(code)
    }

    /// First match at or after `start` in `subject`, as a byte range.
    public func firstMatch(in subject: UnsafeRawBufferPointer, from start: Int = 0) throws(Error) -> Range<Int>? {
        let md = pcre2_match_data_create_from_pattern_8(code, nil)
        defer { pcre2_match_data_free_8(md) }
        return try match(subject, from: start, md)
    }

    private func match(_ subject: UnsafeRawBufferPointer, from start: Int, options: UInt32 = 0,
                       _ md: OpaquePointer?) throws(Error) -> Range<Int>? {
        let base = subject.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(bitPattern: 1)!
        // pcre2_match uses the JIT code automatically when it exists.
        let rc = pcre2_match_8(code, base, subject.count, start, options, md, matchContext)
        if rc == PCRE2_ERROR_NOMATCH { return nil }
        if rc == PCRE2_ERROR_MATCHLIMIT || rc == PCRE2_ERROR_DEPTHLIMIT || rc == PCRE2_ERROR_JIT_STACKLIMIT
            || rc == PCRE2_ERROR_HEAPLIMIT { throw .tooExpensive }
        guard rc > 0 else { throw .matchFailed(code: rc) }
        let ov = pcre2_get_ovector_pointer_8(md)!
        return ov[0]..<ov[1]
    }

    /// Number of non-overlapping matches in `subject`.
    public func countMatches(in subject: UnsafeRawBufferPointer) throws(Error) -> Int {
        let md = pcre2_match_data_create_from_pattern_8(code, nil)
        defer { pcre2_match_data_free_8(md) }
        var n = 0
        var pos = 0
        var afterEmpty = false
        while pos <= subject.count {
            // After an empty match, first look for a non-empty match at the same position (as pcre2demo does).
            let options = afterEmpty ? UInt32(PCRE2_NOTEMPTY_ATSTART) | PCRE2_ANCHORED : 0
            if let r = try match(subject, from: pos, options: options, md) {
                n += 1
                pos = r.upperBound
                afterEmpty = r.isEmpty
            } else if afterEmpty {
                // Step over a whole character: JIT matching would report empty matches inside one.
                pos += 1
                while pos < subject.count, UTF8Util.isContinuation(subject[pos]) { pos += 1 }
                afterEmpty = false
            } else {
                break
            }
        }
        return n
    }
}
