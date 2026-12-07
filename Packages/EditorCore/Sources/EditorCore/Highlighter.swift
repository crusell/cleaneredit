import CTreeSitterGrammars
import CTreeSitterZone
import Darwin
import Dispatch
import Synchronization
import TreeSitter

/// Syntax highlighting with tree-sitter (PLAN 3.7).
///
/// - The parser reads straight from piece-tree leaves (`TSInput`); no contiguous copy of the text.
/// - `update(_:)` is called with each new text snapshot. It finds the changed byte range (common prefix and suffix,
///   skipping shared pieces), applies it to the current tree with `ts_tree_edit`, so node positions match the new
///   text at once, and reparses incrementally on a background queue. Until the new tree lands, the edited old tree
///   is used; `onUpdate` fires when it lands.
/// - `kinds(in:)` runs the highlight query over one byte range only (the caller passes the visible lines).
/// - Thresholds: documents over `sizeLimit` are not highlighted; the caller skips lines over `lineLimit`.
///
/// Used on one thread, the one `deliveryQueue` runs on (the main thread in the app); only parsing runs elsewhere.
public final class Highlighter: @unchecked Sendable {
    /// Highlighting is off for documents larger than this (PLAN 3.7).
    public static let sizeLimit = 20 << 20
    /// Lines longer than this are not highlighted (PLAN 3.7).
    public static let lineLimit = 10 << 10

    public let language: SyntaxLanguage
    /// Called on `deliveryQueue` when a reparse finished (repaint).
    public var onUpdate: (() -> Void)?
    /// Changes whenever the result of `kinds(in:)` may change for the same range (new tree or new text).
    public private(set) var generation = 0
    /// Duration of the last background parse, for measurements.
    public private(set) var lastParseMs: Double = 0
    public private(set) var isParsing = false

    private let deliveryQueue: DispatchQueue
    private let parseQueue: DispatchQueue
    /// Text the current tree describes (edited but perhaps not yet reparsed).
    private var snapshot: PieceTree?
    private var tree: SyntaxTree?
    /// The tree matches `snapshot` exactly (reparsed after the last edit).
    private var treeIsFresh = false
    private var reparseNeeded = false
    private let cursor = QueryCursor()
    private var matchers: [ObjectIdentifier: PCRE2Matcher] = [:]
    private var inline: (snapshot: PieceTree, ranges: [TSRange], tree: SyntaxTree)?
    /// The language's grammar and queries, looked up once (queries run every frame).
    private lazy var grammar = Grammar.load(language)

    public init(language: SyntaxLanguage, deliveryQueue: DispatchQueue = .main) {
        self.language = language
        self.deliveryQueue = deliveryQueue
        parseQueue = DispatchQueue(label: "Highlighter.parse", qos: .userInitiated)
    }

    /// The document's text changed (or is first set). Cheap: the reparse runs in the background.
    public func update(_ text: PieceTree) {
        if let s = snapshot, s.isIdentical(to: text) { return }
        guard text.byteCount <= Self.sizeLimit else {
            purge()
            snapshot = text
            return
        }
        defer { generation &+= 1 }
        guard let old = snapshot, let current = tree, old.byteCount <= Self.sizeLimit else {
            snapshot = text
            tree = nil
            scheduleParse()
            return
        }
        snapshot = text
        guard let edit = Self.edit(from: old, to: text) else {
            if !treeIsFresh { scheduleParse() }
            return
        }
        guard let edited = current.edited(edit) else {
            tree = nil
            scheduleParse()
            return
        }
        tree = edited
        treeIsFresh = false
        inline = nil
        scheduleParse()
    }

    /// Drops the tree (inactive tab, memory pressure, PLAN 3.12). The next `update` parses from scratch.
    public func purge() {
        snapshot = nil
        tree = nil
        inline = nil
        treeIsFresh = false
        generation &+= 1
    }

    /// True once a tree exists for the current text (perhaps the edited previous one).
    public var hasTree: Bool { tree != nil }

    /// The tree has syntax errors (tests).
    var treeHasError: Bool { tree.map { ts_node_has_error(ts_tree_root_node($0.pointer)) } ?? false }

    /// Parses now on the calling thread (tests, measurements): the tree then matches the last `update`.
    public func parseNow() {
        guard let text = snapshot, text.byteCount <= Self.sizeLimit else { return }
        let t0 = nowMs()
        tree = Self.parse(language, text, old: treeIsFresh ? nil : tree)
        lastParseMs = nowMs() - t0
        treeIsFresh = tree != nil
        inline = nil
        generation &+= 1
    }

    private func scheduleParse() {
        guard !isParsing else { reparseNeeded = true; return }
        guard let text = snapshot else { return }
        isParsing = true
        reparseNeeded = false
        let lang = language, old = tree?.copy(), queue = deliveryQueue
        parseQueue.async { [weak self] in
            let t0 = nowMs()
            let result = Self.parse(lang, text, old: old)
            let ms = nowMs() - t0
            guard let self else { return }
            queue.async { self.parsed(result, text: text, ms: ms) }
        }
    }

    private func parsed(_ result: SyntaxTree?, text: PieceTree, ms: Double) {
        isParsing = false
        lastParseMs = ms
        guard let current = snapshot, current.byteCount <= Self.sizeLimit else { return }
        if current.isIdentical(to: text) {
            tree = result
            treeIsFresh = result != nil
        } else if let result, let edit = Self.edit(from: text, to: current) {
            // Edited while parsing: bring the new tree up to date and parse again.
            tree = result.edited(edit)
            reparseNeeded = true
        } else {
            reparseNeeded = true
        }
        inline = nil
        generation &+= 1
        if reparseNeeded { scheduleParse() }
        onUpdate?()
    }

    // MARK: Parsing

    static func parse(_ language: SyntaxLanguage, _ text: PieceTree, old: SyntaxTree?,
                              ranges: [TSRange] = [], grammar: Grammar? = nil) -> SyntaxTree? {
        guard let g = grammar ?? Grammar.load(language) else { return nil }
        // An incremental parse shares the old tree's nodes, so it allocates in the old tree's zone; a fresh parse
        // starts a zone. Markdown inline trees (with ranges) are small and reparsed often: default zone.
        let zone = old.map(\.zone) ?? (ranges.isEmpty ? TreeZone() : nil)
        let t: OpaquePointer? = TreeZone.run(zone) {
            guard let parser = ts_parser_new() else { return nil }
            defer { ts_parser_delete(parser) }
            ts_parser_set_language(parser, g.language)
            if !ranges.isEmpty {
                _ = ranges.withUnsafeBufferPointer { ts_parser_set_included_ranges(parser, $0.baseAddress, UInt32($0.count)) }
            }
            let ctx = InputContext(text)
            let payload = Unmanaged.passUnretained(ctx).toOpaque()
            let input = TSInput(payload: payload, read: readText, encoding: TSInputEncodingUTF8, decode: nil)
            return withExtendedLifetime(ctx) { ts_parser_parse(parser, old?.pointer, input) }
        }
        return t.map { SyntaxTree($0, zone: zone) }
    }

    /// The changed range between two snapshots: bytes before `start` and after the old/new ends are equal. Nil if
    /// the texts are equal, or if line positions are not known yet (the tree is then parsed from scratch).
    static func edit(from old: PieceTree, to new: PieceTree) -> TSInputEdit? {
        let (start, oldEnd, newEnd) = changedRange(old, new)
        guard oldEnd > start || newEnd > start else { return nil }
        guard let s = point(old, start), let oe = point(old, oldEnd), let ne = point(new, newEnd) else {
            return TSInputEdit(start_byte: UInt32.max, old_end_byte: 0, new_end_byte: 0,
                               start_point: TSPoint(), old_end_point: TSPoint(), new_end_point: TSPoint())
        }
        return TSInputEdit(start_byte: UInt32(start), old_end_byte: UInt32(oldEnd), new_end_byte: UInt32(newEnd),
                           start_point: s, old_end_point: oe, new_end_point: ne)
    }

    private static func point(_ t: PieceTree, _ offset: Int) -> TSPoint? {
        guard t.newlinesKnown, let lineStart = t.lineStart(containing: offset) else { return nil }
        return TSPoint(row: UInt32(t.newlines(before: offset)), column: UInt32(offset - lineStart))
    }

    /// Common prefix and suffix of two snapshots. Pieces shared by both (same bytes in the same storage) are skipped
    /// without reading them, so this is proportional to the number of pieces, not bytes, for ordinary edits.
    static func changedRange(_ a: PieceTree, _ b: PieceTree) -> (start: Int, oldEnd: Int, newEnd: Int) {
        let ca = a.chunkList(), cb = b.chunkList()
        let prefix = commonLength(ca, cb, limit: min(a.byteCount, b.byteCount), reversed: false)
        let suffix = commonLength(ca, cb, limit: min(a.byteCount, b.byteCount) - prefix, reversed: true)
        return (prefix, a.byteCount - suffix, b.byteCount - suffix)
    }

    private static func commonLength(_ a: [UnsafeRawBufferPointer], _ b: [UnsafeRawBufferPointer], limit: Int,
                                     reversed: Bool) -> Int {
        var i = 0, j = 0, oi = 0, oj = 0, total = 0
        while i < a.count, j < b.count, total < limit {
            let x = reversed ? a[a.count - 1 - i] : a[i], y = reversed ? b[b.count - 1 - j] : b[j]
            let n = min(x.count - oi, y.count - oj, limit - total)
            // Forward: the run starts `oi` into x. Reversed: it ends `oi` before x's end.
            let px = x.baseAddress! + (reversed ? x.count - oi - n : oi)
            let py = y.baseAddress! + (reversed ? y.count - oj - n : oj)
            if px != py && memcmp(px, py, n) != 0 {
                var k = 0
                if reversed {
                    while px.load(fromByteOffset: n - 1 - k, as: UInt8.self) == py.load(fromByteOffset: n - 1 - k, as: UInt8.self) { k += 1 }
                } else {
                    while px.load(fromByteOffset: k, as: UInt8.self) == py.load(fromByteOffset: k, as: UInt8.self) { k += 1 }
                }
                return total + k
            }
            total += n; oi += n; oj += n
            if oi == x.count { i += 1; oi = 0 }
            if oj == y.count { j += 1; oj = 0 }
        }
        return total
    }

    // MARK: Queries

    /// Highlight kind of each byte of `range` (`.plain` where nothing applies). Runs the highlight query over that
    /// range only. Empty if there is no tree yet.
    public func kinds(in range: Range<Int>) -> [HighlightKind] {
        guard let tree, let text = snapshot, let g = grammar else { return [] }
        let r = range.clamped(to: 0..<text.byteCount)
        guard !r.isEmpty else { return [] }
        var out = [HighlightKind](repeating: .plain, count: r.count)
        paint(g.highlights, tree: tree, text: text, range: r, into: &out)
        if language == .markdown { paintInline(g, tree: tree, text: text, range: r, into: &out) }
        return out
    }

    /// Paints the captures of `query` over `out`: outer nodes first, inner ones over them; for one node the last
    /// matching pattern in the query wins (tree-sitter-highlight's rule; the cursor returns a node's captures in
    /// pattern order).
    private func paint(_ query: HighlightQuery, tree: SyntaxTree, text: PieceTree, range: Range<Int>,
                       into out: inout [HighlightKind]) {
        struct Hit { var start: Int; var end: Int; var kind: HighlightKind; var order: Int }
        var hits: [Hit] = []
        cursor.run(query.query, node: ts_tree_root_node(tree.pointer), range: range) { match, captureIndex in
            let cap = match.captures[Int(captureIndex)]
            guard let kind = query.kinds[Int(cap.index)] else { return true }
            if !query.predicates[Int(match.pattern_index)].isEmpty,
               !evaluate(query.predicates[Int(match.pattern_index)], match: match, text: text) {
                return false
            }
            let s = Int(ts_node_start_byte(cap.node)), e = Int(ts_node_end_byte(cap.node))
            if e > s { hits.append(Hit(start: s, end: e, kind: kind, order: hits.count)) }
            return true
        }
        hits.sort { ($0.start, -$0.end, $0.order) < ($1.start, -$1.end, $1.order) }
        for h in hits {
            let a = max(h.start, range.lowerBound) - range.lowerBound, b = min(h.end, range.upperBound) - range.lowerBound
            if a < b { for i in a..<b { out[i] = h.kind } }
        }
    }

    /// Markdown inline content (emphasis, code spans, links) is a second grammar over the block tree's `inline`
    /// nodes. Only the inline nodes intersecting `range` are parsed, with included ranges; the last result is kept.
    private func paintInline(_ g: Grammar, tree: SyntaxTree, text: PieceTree, range: Range<Int>,
                             into out: inout [HighlightKind]) {
        guard let inlineQuery = g.inlineNodes, let ig = Grammar.loadMarkdownInline() else { return }
        var ranges: [TSRange] = []
        cursor.run(inlineQuery.query, node: ts_tree_root_node(tree.pointer), range: range) { match, i in
            let n = match.captures[Int(i)].node
            let r = TSRange(start_point: ts_node_start_point(n), end_point: ts_node_end_point(n),
                            start_byte: ts_node_start_byte(n), end_byte: ts_node_end_byte(n))
            if r.end_byte > r.start_byte, ranges.last.map({ r.start_byte >= $0.end_byte }) ?? true { ranges.append(r) }
            return true
        }
        guard !ranges.isEmpty else { return }
        let inlineTree: SyntaxTree
        if let c = inline, c.snapshot.isIdentical(to: text), c.ranges.elementsEqual(ranges, by: Self.sameRange) {
            inlineTree = c.tree
        } else {
            guard let t = Self.parse(.markdown, text, old: nil, ranges: ranges, grammar: ig) else { return }
            inline = (text, ranges, t)
            inlineTree = t
        }
        paint(ig.highlights, tree: inlineTree, text: text, range: range, into: &out)
    }

    private static func sameRange(_ a: TSRange, _ b: TSRange) -> Bool {
        a.start_byte == b.start_byte && a.end_byte == b.end_byte
    }

    private func evaluate(_ predicates: [Predicate], match: TSQueryMatch, text: PieceTree) -> Bool {
        func nodes(_ capture: UInt32) -> [TSNode] {
            (0..<Int(match.capture_count)).compactMap { match.captures[$0].index == capture ? match.captures[$0].node : nil }
        }
        func bytes(_ n: TSNode) -> [UInt8] {
            text.copyBytes(Int(ts_node_start_byte(n))..<Int(ts_node_end_byte(n)))
        }
        for p in predicates {
            switch p {
            case .equal(let cap, let value, let negate, let any):
                let ns = nodes(cap)
                let test: (TSNode) -> Bool
                switch value {
                case .text(let s): test = { bytes($0) == s }
                case .capture(let other):
                    let rhs = nodes(other).first.map(bytes)
                    test = { bytes($0) == rhs }
                }
                if !check(ns, test, negate: negate, any: any) { return false }
            case .match(let cap, let regex, let negate, let any):
                guard let regex else { return false }
                let m = matcher(regex)
                let ok = check(nodes(cap), { n in
                    let b = bytes(n)
                    return b.withUnsafeBytes { buf in
                        if case .match = (try? m.match(buf, from: 0)) ?? .none { return true }
                        return false
                    }
                }, negate: negate, any: any)
                if !ok { return false }
            case .anyOf(let cap, let values, let negate):
                if !check(nodes(cap), { values.contains(bytes($0)) }, negate: negate, any: false) { return false }
            case .never:
                return false
            }
        }
        return true
    }

    /// All nodes (or any, for the `any-` forms) pass; negated forms pass when the test fails. No nodes: passes.
    private func check(_ nodes: [TSNode], _ test: (TSNode) -> Bool, negate: Bool, any: Bool) -> Bool {
        guard !nodes.isEmpty else { return true }
        return any ? nodes.contains { test($0) != negate } : nodes.allSatisfy { test($0) != negate }
    }

    private func matcher(_ regex: PCRE2Regex) -> PCRE2Matcher {
        if let m = matchers[ObjectIdentifier(regex)] { return m }
        let m = regex.makeMatcher(matchLimit: 100_000)
        matchers[ObjectIdentifier(regex)] = m
        return m
    }
}

// MARK: - tree-sitter wrappers

/// An immutable tree-sitter tree; each holder owns its own copy (`ts_tree_copy` is cheap and thread-safe).
final class SyntaxTree: @unchecked Sendable {
    let pointer: OpaquePointer
    /// The zone the tree's nodes live in (nil: the default zone). Every tree sharing those nodes keeps it alive.
    let zone: TreeZone?

    init(_ pointer: OpaquePointer, zone: TreeZone?) {
        self.pointer = pointer
        self.zone = zone
    }

    deinit { TreeZone.run(zone) { ts_tree_delete(pointer) } }     // the zone itself goes after this, if last

    func copy() -> SyntaxTree { SyntaxTree(TreeZone.run(zone) { ts_tree_copy(pointer) }, zone: zone) }

    /// A copy with `edit` applied (node positions follow the new text). Nil for an edit without line positions.
    func edited(_ edit: TSInputEdit) -> SyntaxTree? {
        guard edit.start_byte != UInt32.max else { return nil }
        let t = copy()
        var e = edit
        TreeZone.run(zone) { ts_tree_edit(t.pointer, &e) }     // copies shared nodes it changes
        return t
    }
}

/// A malloc zone for one family of syntax trees (see CTreeSitterZone): destroyed, with all its pages, when the last
/// tree in it goes.
final class TreeZone: @unchecked Sendable {
    let zone: UnsafeMutableRawPointer

    init() {
        ce_tszone_install()
        zone = ce_tszone_create()
    }

    deinit { ce_tszone_destroy(zone) }

    /// Runs `body` with tree-sitter allocating in `zone` (the default zone for nil) on this thread.
    static func run<T>(_ zone: TreeZone?, _ body: () -> T) -> T {
        let previous = ce_tszone_enter(zone?.zone)
        defer { ce_tszone_leave(previous) }
        return withExtendedLifetime(zone) { body() }
    }
}

private final class InputContext {
    let text: PieceTree
    init(_ text: PieceTree) { self.text = text }
}

nonisolated(unsafe) private let emptyInput: UnsafePointer<CChar> = {
    let p = UnsafeMutablePointer<CChar>.allocate(capacity: 1)
    p.pointee = 0
    return UnsafePointer(p)
}()

/// `TSInput.read`: the piece-tree chunk starting at `byteIndex` (pieces are at most 64 KB).
private func readText(_ payload: UnsafeMutableRawPointer?, _ byteIndex: UInt32, _ point: TSPoint,
                      _ bytesRead: UnsafeMutablePointer<UInt32>?) -> UnsafePointer<CChar>? {
    let ctx = Unmanaged<InputContext>.fromOpaque(payload!).takeUnretainedValue()
    let start = Int(byteIndex)
    var result = emptyInput
    var count = 0
    if start < ctx.text.byteCount {
        ctx.text.forEachChunk(in: start..<ctx.text.byteCount) { c in
            result = c.baseAddress!.assumingMemoryBound(to: CChar.self)
            count = c.count
            return false
        }
    }
    bytesRead?.pointee = UInt32(count)
    return result
}

final class QueryCursor {
    private let cursor: OpaquePointer

    init() {
        ce_tszone_install()
        cursor = ts_query_cursor_new()
    }

    deinit { ts_query_cursor_delete(cursor) }

    /// Calls `body` for each capture in `range`; `body` returns false to drop the rest of that match.
    func run(_ query: OpaquePointer, node: TSNode, range: Range<Int>, _ body: (TSQueryMatch, UInt32) -> Bool) {
        ts_query_cursor_set_byte_range(cursor, UInt32(range.lowerBound), UInt32(range.upperBound))
        ts_query_cursor_exec(cursor, query, node)
        var match = TSQueryMatch()
        var index: UInt32 = 0
        while ts_query_cursor_next_capture(cursor, &match, &index) {
            if !body(match, index) { ts_query_cursor_remove_match(cursor, match.id) }
        }
    }
}

extension PieceTree {
    /// The document's contiguous runs, in order.
    func chunkList() -> [UnsafeRawBufferPointer] {
        var out: [UnsafeRawBufferPointer] = []
        forEachChunk(in: 0..<byteCount) { out.append($0); return true }
        return out
    }
}

// MARK: - Grammars and queries

/// A text predicate of a query pattern (`#eq?`, `#match?`, `#any-of?` and their `not-`/`any-` forms). Other
/// predicates and directives (`#set!`, `#is?`) cannot be evaluated here and pass. There is no locals query, so
/// `#is-not? local` is decided by the pattern's other predicates: with a name test (JS `console`, `require`) the
/// node is assumed global and it passes; alone (Ruby's catch-all `(identifier)`, which would otherwise color every
/// variable as a method) it never passes.
enum Predicate: @unchecked Sendable {
    enum Value { case text([UInt8]), capture(UInt32) }
    case equal(UInt32, Value, negate: Bool, any: Bool)
    case match(UInt32, PCRE2Regex?, negate: Bool, any: Bool)
    case anyOf(UInt32, Set<[UInt8]>, negate: Bool)
    case never
}

/// A compiled query with the highlight kind of each capture and the predicates of each pattern. Immutable; shared
/// by all highlighters of a language.
final class HighlightQuery: @unchecked Sendable {
    let query: OpaquePointer
    let kinds: [HighlightKind?]
    let predicates: [[Predicate]]

    /// Nil if the query does not compile against `language` (reported by `Grammar.check`).
    init?(_ source: String, language: OpaquePointer, error: inout String?) {
        var offset: UInt32 = 0
        var type = TSQueryErrorNone
        let utf8 = Array(source.utf8)
        guard let q = ts_query_new(language, utf8, UInt32(utf8.count), &offset, &type) else {
            let line = utf8.prefix(Int(offset)).filter { $0 == 10 }.count + 1
            error = "query error \(type.rawValue) at line \(line)"
            return nil
        }
        query = q
        kinds = (0..<ts_query_capture_count(q)).map { i in
            var len: UInt32 = 0
            let p = ts_query_capture_name_for_id(q, i, &len)!
            return HighlightKind.forCapture(String(decoding: UnsafeRawBufferPointer(start: p, count: Int(len)), as: UTF8.self))
        }
        predicates = (0..<ts_query_pattern_count(q)).map { Self.predicates(q, pattern: $0) }
    }

    deinit { ts_query_delete(query) }

    private static func predicates(_ q: OpaquePointer, pattern: UInt32) -> [Predicate] {
        var count: UInt32 = 0
        guard let steps = ts_query_predicates_for_pattern(q, pattern, &count), count > 0 else { return [] }
        func string(_ id: UInt32) -> String {
            var len: UInt32 = 0
            let p = ts_query_string_value_for_id(q, id, &len)!
            return String(decoding: UnsafeRawBufferPointer(start: p, count: Int(len)), as: UTF8.self)
        }
        var out: [Predicate] = []
        var notLocal = false
        var i = 0
        while i < Int(count) {
            var args: [TSQueryPredicateStep] = []
            while i < Int(count), steps[i].type != TSQueryPredicateStepTypeDone { args.append(steps[i]); i += 1 }
            i += 1
            guard let first = args.first, first.type == TSQueryPredicateStepTypeString else { continue }
            var name = string(first.value_id)
            let rest = args.dropFirst()
            let negate = name.hasPrefix("not-")
            if negate { name.removeFirst(4) }
            let any = name.hasPrefix("any-") && name != "any-of?"
            if any { name.removeFirst(4) }
            if name == "is-not?", rest.count == 1, let v = rest.first, v.type == TSQueryPredicateStepTypeString,
               string(v.value_id) == "local" {
                notLocal = true
                continue
            }
            guard let cap = rest.first, cap.type == TSQueryPredicateStepTypeCapture else { continue }
            let values = rest.dropFirst()
            switch name {
            case "eq?":
                guard let v = values.first else { continue }
                let value: Predicate.Value = v.type == TSQueryPredicateStepTypeCapture ? .capture(v.value_id)
                    : .text(Array(string(v.value_id).utf8))
                out.append(.equal(cap.value_id, value, negate: negate, any: any))
            case "match?", "lua-match?":
                guard let v = values.first, v.type == TSQueryPredicateStepTypeString else { continue }
                out.append(.match(cap.value_id, try? PCRE2Regex(string(v.value_id)), negate: negate, any: any))
            case "any-of?":
                out.append(.anyOf(cap.value_id, Set(values.map { Array(string($0.value_id).utf8) }), negate: negate))
            default:
                continue
            }
        }
        if notLocal && out.isEmpty { out.append(.never) }
        return out
    }
}

/// A language's grammar and compiled queries, loaded on first use and kept (PLAN 3.12: grammars initialized on
/// first use).
final class Grammar: @unchecked Sendable {
    let language: OpaquePointer
    let highlights: HighlightQuery
    /// Markdown: query for the block tree's nodes that hold inline content.
    let inlineNodes: HighlightQuery?

    private init(language: OpaquePointer, highlights: HighlightQuery, inlineNodes: HighlightQuery?) {
        self.language = language
        self.highlights = highlights
        self.inlineNodes = inlineNodes
    }

    private static let cache = Mutex<[String: Grammar]>([:])
    private static let errors = Mutex<[String: String]>([:])

    static func load(_ l: SyntaxLanguage) -> Grammar? {
        let (fn, queries) = source(l)
        return load(key: l.rawValue, fn, queries, inline: l == .markdown)
    }

    static func loadMarkdownInline() -> Grammar? {
        load(key: "markdown_inline", tree_sitter_markdown_inline, ["markdown_inline"], inline: false)
    }

    /// Compiles every language's queries; returns the failures (tests).
    static func check() -> [String: String] {
        for l in SyntaxLanguage.allCases { _ = load(l) }
        _ = loadMarkdownInline()
        return errors.withLock { $0 }
    }

    private static func load(key: String, _ fn: () -> OpaquePointer?, _ queries: [String], inline: Bool) -> Grammar? {
        ce_tszone_install()     // before the first tree-sitter call; trees come from grammars, so this covers parsing
        return cache.withLock { cache in
            if let g = cache[key] { return g }
            guard let lang = fn() else { return nil }
            var source = queries.compactMap { ce_highlight_query($0).map { String(cString: $0) } }.joined(separator: "\n")
            source += "\n" + (overrides[key] ?? "")
            var error: String?
            guard let q = HighlightQuery(source, language: lang, error: &error) else {
                errors.withLock { $0[key] = error ?? "query error" }
                return nil
            }
            var nodes: HighlightQuery?
            if inline { nodes = HighlightQuery("[(inline) (pipe_table_cell)] @inline", language: lang, error: &error) }
            let g = Grammar(language: lang, highlights: q, inlineNodes: nodes)
            cache[key] = g
            return g
        }
    }

    /// Patterns appended to an upstream query. Later patterns win for a node, and tree-sitter-json lists its key
    /// pattern before `(string) @string`, so keys would look like other strings.
    private static let overrides: [String: String] = [
        "json": "(pair key: (_) @string.special.key)",
    ]

    /// Grammar function and highlight query files, in precedence order (as each grammar's tree-sitter.json lists
    /// them: TypeScript and TSX extend JavaScript's queries, C++ extends C's).
    private static func source(_ l: SyntaxLanguage) -> (() -> OpaquePointer?, [String]) {
        switch l {
        case .markdown: (tree_sitter_markdown, ["markdown"])
        case .json: (tree_sitter_json, ["json"])
        case .yaml: (tree_sitter_yaml, ["yaml"])
        case .toml: (tree_sitter_toml, ["toml"])
        case .html: (tree_sitter_html, ["html"])
        case .xml: (tree_sitter_xml, ["xml"])
        case .css: (tree_sitter_css, ["css"])
        case .javascript: (tree_sitter_javascript, ["javascript", "javascript-jsx", "javascript-params"])
        case .typescript: (tree_sitter_typescript, ["typescript", "javascript"])
        case .tsx: (tree_sitter_tsx, ["typescript", "javascript-jsx", "javascript"])
        case .python: (tree_sitter_python, ["python"])
        case .rust: (tree_sitter_rust, ["rust"])
        case .swift: (tree_sitter_swift, ["swift"])
        case .go: (tree_sitter_go, ["go"])
        case .c: (tree_sitter_c, ["c"])
        case .cpp: (tree_sitter_cpp, ["c", "cpp"])
        case .csharp: (tree_sitter_c_sharp, ["c_sharp"])
        case .java: (tree_sitter_java, ["java"])
        case .kotlin: (tree_sitter_kotlin, ["kotlin"])
        case .php: (tree_sitter_php, ["php"])
        case .ruby: (tree_sitter_ruby, ["ruby"])
        case .shell: (tree_sitter_bash, ["bash"])
        case .sql: (tree_sitter_sql, ["sql"])
        }
    }
}

/// Where decompressed grammar tables are cached (the app passes its container's Caches directory); see
/// Vendor/tree-sitter-grammars/README.md. Call before the first highlighter parses.
public func setGrammarCacheDirectory(_ path: String) {
    ce_grammar_set_cache_directory(path)
}

private func nowMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }
