import Darwin
import cmark_gfm
import cmark_gfm_extensions

/// One top-level block of a rendered Markdown document (PLAN 6 preview): its HTML and the source lines it came
/// from, used for scroll sync and for replacing only the blocks that changed.
public struct MarkdownBlock: Equatable, Sendable {
    public let html: String
    /// Source lines, 1-based and inclusive. Nil for blocks out of source order (footnote definitions, which
    /// cmark-gfm moves to the end of the document).
    public let lines: ClosedRange<Int>?

    public init(html: String, lines: ClosedRange<Int>?) {
        self.html = html
        self.lines = lines
    }
}

/// Markdown to HTML with cmark-gfm: CommonMark plus tables, strikethrough, autolinks, task lists, footnotes and
/// the tag filter (PLAN 6). Raw HTML is passed through (`CMARK_OPT_UNSAFE`): the preview runs no page script and
/// blocks remote loads, and the tag filter escapes `<script>`, `<iframe>` and the other tags GitHub filters.
/// By default a single line break inside a paragraph shows as a line break (`hardBreaks`), as in GitHub comments,
/// instead of being joined into one line as strict CommonMark does.
public enum MarkdownRenderer {
    /// The GFM extensions the preview uses.
    public static let gfmExtensions = ["table", "strikethrough", "autolink", "tagfilter", "tasklist"]

    private static let registered: Bool = {
        cmark_gfm_core_extensions_ensure_registered()
        return true
    }()

    /// The document as top-level blocks. Their HTML concatenated is the whole document's HTML.
    public static func blocks(_ text: UnsafeRawBufferPointer, extensions: [String] = gfmExtensions,
                              footnotes: Bool = true, hardBreaks: Bool = true) -> [MarkdownBlock] {
        precondition(registered)
        var options = CMARK_OPT_UNSAFE | CMARK_OPT_VALIDATE_UTF8
        if hardBreaks { options |= CMARK_OPT_HARDBREAKS }
        if footnotes { options |= CMARK_OPT_FOOTNOTES }
        guard let parser = cmark_parser_new(options) else { return [] }
        defer { cmark_parser_free(parser) }
        for name in extensions {
            guard let ext = cmark_find_syntax_extension(name) else { preconditionFailure("no cmark extension \(name)") }
            cmark_parser_attach_syntax_extension(parser, ext)
        }
        if let base = text.baseAddress, text.count > 0 {
            cmark_parser_feed(parser, base.assumingMemoryBound(to: CChar.self), text.count)
        }
        guard let doc = cmark_parser_finish(parser) else { return [] }
        defer { cmark_node_free(doc) }
        let exts = cmark_parser_get_syntax_extensions(parser)

        var out: [MarkdownBlock] = []
        var notes: [UnsafeMutablePointer<cmark_node>] = []
        var node = cmark_node_first_child(doc)
        while let n = node {
            node = cmark_node_next(n)
            if cmark_node_get_type(n) == CMARK_NODE_FOOTNOTE_DEFINITION { notes.append(n); continue }
            let start = Int(cmark_node_get_start_line(n)), end = Int(cmark_node_get_end_line(n))
            out.append(MarkdownBlock(html: render(n, options, exts), lines: start...max(start, end)))
        }
        // The renderer wraps all footnote definitions in one section: render them together, under a document.
        if !notes.isEmpty, let holder = cmark_node_new(CMARK_NODE_DOCUMENT) {
            for n in notes {
                cmark_node_unlink(n)
                cmark_node_append_child(holder, n)
            }
            out.append(MarkdownBlock(html: render(holder, options, exts), lines: nil))
            cmark_node_free(holder)
        }
        return out
    }

    public static func blocks(_ bytes: [UInt8], extensions: [String] = gfmExtensions, footnotes: Bool = true,
                              hardBreaks: Bool = true) -> [MarkdownBlock] {
        bytes.withUnsafeBytes { blocks($0, extensions: extensions, footnotes: footnotes, hardBreaks: hardBreaks) }
    }

    /// The whole document's HTML (the blocks concatenated).
    public static func html(_ text: String, extensions: [String] = gfmExtensions, footnotes: Bool = true,
                            hardBreaks: Bool = true) -> String {
        blocks(Array(text.utf8), extensions: extensions, footnotes: footnotes, hardBreaks: hardBreaks).map(\.html).joined()
    }

    private static func render(_ node: UnsafeMutablePointer<cmark_node>, _ options: Int32, _ exts: UnsafeMutablePointer<cmark_llist>?) -> String {
        guard let c = cmark_render_html(node, options, exts) else { return "" }
        defer { free(c) }
        return String(cString: c)
    }
}

/// The change from one rendering to the next: one run of blocks replaced, the blocks after it unchanged except
/// for a uniform line shift (typing changes one block; a new line shifts all those below).
public struct MarkdownBlockDiff: Equatable, Sendable {
    /// Old blocks `start ..< start + removed` are replaced by `inserted`.
    public let start: Int
    public let removed: Int
    public let inserted: [MarkdownBlock]
    /// Added to the source lines of the unchanged blocks after the replaced run.
    public let lineDelta: Int

    public var isEmpty: Bool { removed == 0 && inserted.isEmpty && lineDelta == 0 }

    public init(old: [MarkdownBlock], new: [MarkdownBlock]) {
        var p = 0
        while p < old.count, p < new.count, old[p] == new[p] { p += 1 }
        var s = 0, delta: Int?
        while s < old.count - p, s < new.count - p {
            let a = old[old.count - 1 - s], b = new[new.count - 1 - s]
            guard a.html == b.html else { break }
            if let x = a.lines, let y = b.lines {
                let d = y.lowerBound - x.lowerBound
                guard x.count == y.count, delta == nil || d == delta else { break }
                delta = d
            } else if (a.lines == nil) != (b.lines == nil) {
                break
            }
            s += 1
        }
        start = p
        removed = old.count - p - s
        inserted = Array(new[p..<(new.count - s)])
        lineDelta = delta ?? 0
    }

    /// `old` with the diff applied.
    public func apply(to old: [MarkdownBlock]) -> [MarkdownBlock] {
        var out = Array(old[..<start]) + inserted
        for b in old[(start + removed)...] {
            out.append(MarkdownBlock(html: b.html, lines: b.lines.map { ($0.lowerBound + lineDelta)...($0.upperBound + lineDelta) }))
        }
        return out
    }
}
