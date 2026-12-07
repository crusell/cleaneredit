import AppKit
import CoreText
import EditorCore

/// Editor font and the metrics derived from it.
@MainActor
struct TextStyle {
    let font: CTFont
    let advance: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let rowHeight: CGFloat
    let baseline: CGFloat
    let tabWidth: CGFloat

    init(font ns: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular), scale: CGFloat) {
        font = ns as CTFont
        var glyph = CGGlyph(0)
        var zero: UniChar = 0x30
        CTFontGetGlyphsForCharacters(font, &zero, &glyph, 1)
        var adv = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &adv, 1)
        advance = adv.width
        ascent = CTFontGetAscent(font)
        descent = CTFontGetDescent(font)
        // Pixel-aligned rows so text and quads stay crisp.
        rowHeight = ((ascent + descent) * 1.3 * scale).rounded(.up) / scale
        baseline = (((rowHeight - ascent - descent) / 2 + ascent) * scale).rounded() / scale
        tabWidth = advance * 4
    }
}

/// A shaped segment of a line: glyph positions plus the UTF-16 ↔ byte mapping for carets and hit testing.
final class ShapedLine {
    struct Glyph {
        let font: UInt16
        let glyph: CGGlyph
        let x: Float
        /// Segment-relative byte offset of the character the glyph draws (syntax colors).
        let byte: UInt32
    }

    let line: CTLine
    let glyphs: [Glyph]
    let width: CGFloat
    let window: TextWindow
    var lastUsed = 0

    init(line: CTLine, glyphs: [Glyph], width: CGFloat, window: TextWindow) {
        self.line = line
        self.glyphs = glyphs
        self.width = width
        self.window = window
    }

    var byteCount: Int { window.range.count }

    /// X of the caret before segment-relative byte `b`.
    func caretX(_ b: Int) -> CGFloat {
        CTLineGetOffsetForStringIndex(line, window.utf16Offset(forByte: b), nil)
    }

    /// Segment-relative byte offset of the caret nearest to `x`.
    func byteOffset(atX x: CGFloat) -> Int {
        let i = CTLineGetStringIndexForPosition(line, CGPoint(x: x, y: 0))
        return window.byteOffset(forUTF16: i == kCFNotFound ? 0 : i)
    }

    /// Index of the first glyph whose x is >= `x` (glyph x increases left to right; segments are LTR-shaped).
    func firstGlyph(atOrAfter x: Float) -> Int {
        var lo = 0, hi = glyphs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if glyphs[mid].x < x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/// Core Text shaping (PLAN 3.4) with an LRU cache keyed by segment bytes, so a line keeps its shaping
/// across scrolling and across edits elsewhere. One shaper per backing scale, shared by every window's editor
/// view (PLAN 3.13): the cache is keyed by text, not by document, so windows showing the same lines share them. Bounded by count and by total source bytes: a shaped line
/// costs roughly 60 bytes of memory per source byte (CTLine runs, glyph array, UTF-16 map), so 192 KB of
/// source is about 12 MB, enough for several screens of ordinary lines plus a few long-line segments.
@MainActor
final class LineShaper {
    static let maxEntries = 512
    static let maxBytes = 192 << 10

    private(set) var style: TextStyle
    private var cache: [[UInt8]: ShapedLine] = [:]
    private var cachedBytes = 0
    private var clock = 0
    // Shared by all shapers: glyph font indices key the shared glyph atlas, so an index must mean the same
    // font in every view.
    private static var sharedFonts: [CTFont] = []
    private static var sharedFontIsColor: [Bool] = []
    private static var fontIndex: [String: UInt16] = [:]
    var fonts: [CTFont] { Self.sharedFonts }
    var fontIsColor: [Bool] { Self.sharedFontIsColor }
    private var attributes: [NSAttributedString.Key: Any]
    var shapedThisFrame = 0

    private static var byScale: [CGFloat: LineShaper] = [:]

    /// The shaper for `scale` and the editor font in Settings, shared by all editor views on screens of that
    /// scale. A font change replaces it (and empties the glyph atlas of the old font's glyphs).
    static func shared(scale: CGFloat) -> LineShaper {
        let font = Preferences.editorFont
        if let s = byScale[scale], CTFontCopyPostScriptName(s.style.font) as String == font.fontName,
           CTFontGetSize(s.style.font) == font.pointSize { return s }
        if byScale[scale] != nil { Renderer.shared?.atlas.purge() }
        let s = LineShaper(style: TextStyle(font: font, scale: scale))
        byScale[scale] = s
        return s
    }

    /// Memory pressure (PLAN 3.12): every shared cache.
    static func purgeAll() { for s in byScale.values { s.purge() } }

    init(style: TextStyle) {
        self.style = style
        let para = NSMutableParagraphStyle()
        para.defaultTabInterval = style.tabWidth
        para.tabStops = []
        attributes = [.font: style.font, .paragraphStyle: para,
                      // Ligatures off: code reads better and caret stops stay per character.
                      .ligature: 0]
    }

    func beginFrame() { clock += 1; shapedThisFrame = 0 }

    func purge() {
        cache.removeAll(keepingCapacity: false)
        cachedBytes = 0
    }

    func shape(_ bytes: [UInt8]) -> ShapedLine {
        if let hit = cache[bytes] {
            hit.lastUsed = clock
            return hit
        }
        shapedThisFrame += 1
        let window = TextWindow(bytes: bytes, at: 0)
        let attr = NSAttributedString(string: window.string, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attr)
        var glyphs: [ShapedLine.Glyph] = []
        glyphs.reserveCapacity(window.length)
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let font = (attrs[kCTFontAttributeName] as! CTFont?) ?? style.font
            let fi = index(of: font)
            var ids = [CGGlyph](repeating: 0, count: n)
            var pos = [CGPoint](repeating: .zero, count: n)
            var chars = [CFIndex](repeating: 0, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: n), &ids)
            CTRunGetPositions(run, CFRange(location: 0, length: n), &pos)
            CTRunGetStringIndices(run, CFRange(location: 0, length: n), &chars)
            for k in 0..<n {
                glyphs.append(.init(font: fi, glyph: ids[k], x: Float(pos[k].x),
                                    byte: UInt32(window.byteOffset(forUTF16: chars[k]))))
            }
        }
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let shaped = ShapedLine(line: line, glyphs: glyphs, width: width, window: window)
        shaped.lastUsed = clock
        cache[bytes] = shaped
        cachedBytes += bytes.count
        if cache.count > Self.maxEntries || cachedBytes > Self.maxBytes { evict() }
        return shaped
    }

    private func index(of font: CTFont) -> UInt16 {
        let key = "\(CTFontCopyPostScriptName(font))@\(CTFontGetSize(font))"
        if let i = Self.fontIndex[key] { return i }
        let i = UInt16(Self.sharedFonts.count)
        Self.sharedFonts.append(font)
        Self.sharedFontIsColor.append(CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs))
        Self.fontIndex[key] = i
        return i
    }

    /// Drop least recently used entries down to 3/4 of the limits, never ones used in the current frame.
    private func evict() {
        let sorted = cache.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (key, value) in sorted {
            if cache.count <= Self.maxEntries * 3 / 4 && cachedBytes <= Self.maxBytes * 3 / 4 { break }
            if value.lastUsed == clock { break }
            cache[key] = nil
            cachedBytes -= key.count
        }
    }
}
