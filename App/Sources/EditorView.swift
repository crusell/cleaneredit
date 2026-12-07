import AppKit
import EditorCore
import Metal
import QuartzCore
import os

/// Custom editor view (PLAN 3.4): owns scrolling (no NSScrollView), renders with Metal on demand, and keeps the
/// scroll position as a byte anchor. One code path for every file size.
@MainActor
final class EditorView: NSView {
    struct Segment {
        let range: Range<Int>
        /// Document x of the segment origin.
        let x: CGFloat
        let shaped: ShapedLine
    }

    struct Row {
        let lineStart: Int
        /// End of displayed text (excludes the newline and a trailing CR).
        let lineEnd: Int
        /// Start of the next line, or nil when this is the last line or its end is not known yet.
        let next: Int?
        let y: CGFloat
        let segments: [Segment]
        /// False for a row that starts at a wrap point inside its line.
        var startsLine = true
        /// False for a row that ends at a wrap point (its line continues on the next row).
        var endsLine = true

        /// True if the caret at `offset` sits on this row (a line's newline position belongs to it).
        func contains(_ offset: Int) -> Bool {
            offset >= lineStart && (offset <= lineEnd || next.map { offset < $0 } ?? true)
        }
    }

    struct Theme {
        let background: MTLClearColor
        let text: UInt32
        let selection: UInt32
        let currentLine: UInt32
        let marked: UInt32
        let match: UInt32
        let caret: CGColor
        let caretQuad: UInt32
        let minimapText: UInt32
        let lineNumber: UInt32
        let minimapBox: UInt32
        let minimapMark: UInt32
        /// Text color per `HighlightKind` (raw value), and the minimap's (translucent) versions.
        let syntax: [UInt32]
        let minimapSyntax: [UInt32]

        var backgroundPacked: UInt32 { packColor(background.red, background.green, background.blue) }

        static func current(dark: Bool) -> Theme { dark ? darkTheme : lightTheme }

        private static let darkTheme = make(dark: true)
        private static let lightTheme = make(dark: false)

        /// Syntax colors (PLAN 3.7), indexed by `HighlightKind`. Plain uses the text color.
        private static func syntaxColors(dark: Bool, text: UInt32, alpha: Double) -> [UInt32] {
            typealias RGB = (Double, Double, Double)
            let table: [HighlightKind: (dark: RGB, light: RGB)] = [
                .comment: ((0.50, 0.56, 0.52), (0.42, 0.47, 0.44)),
                .keyword: ((0.99, 0.37, 0.64), (0.61, 0.14, 0.58)),
                .string: ((0.99, 0.49, 0.42), (0.77, 0.10, 0.09)),
                .stringSpecial: ((0.92, 0.67, 0.36), (0.65, 0.35, 0.00)),
                .number: ((0.85, 0.79, 0.49), (0.11, 0.00, 0.81)),
                .constant: ((0.85, 0.79, 0.49), (0.11, 0.00, 0.81)),
                .builtin: ((0.72, 0.58, 0.96), (0.42, 0.21, 0.66)),
                .function: ((0.40, 0.80, 0.83), (0.20, 0.43, 0.45)),
                .type: ((0.45, 0.87, 0.75), (0.11, 0.43, 0.55)),
                .property: ((0.58, 0.77, 0.96), (0.25, 0.32, 0.62)),
                .attribute: ((0.86, 0.64, 0.42), (0.51, 0.37, 0.00)),
                .tag: ((0.99, 0.37, 0.64), (0.61, 0.14, 0.58)),
                .operator: ((0.80, 0.80, 0.82), (0.25, 0.25, 0.28)),
                .punctuation: ((0.66, 0.66, 0.69), (0.38, 0.38, 0.41)),
                .label: ((0.85, 0.79, 0.49), (0.45, 0.33, 0.00)),
                .heading: ((0.58, 0.77, 0.96), (0.11, 0.36, 0.70)),
                .emphasis: ((0.88, 0.70, 0.90), (0.45, 0.20, 0.55)),
                .strong: ((1.00, 0.85, 0.55), (0.55, 0.30, 0.00)),
                .link: ((0.42, 0.64, 1.00), (0.00, 0.38, 0.85)),
                .code: ((0.99, 0.49, 0.42), (0.77, 0.10, 0.09)),
            ]
            return HighlightKind.allCases.map { k in
                guard let c = table[k] else { return text }
                let (r, g, b) = dark ? c.dark : c.light
                return packColor(r, g, b, alpha)
            }
        }

        private static func make(dark: Bool) -> Theme {
            let text = dark ? packColor(0.86, 0.86, 0.86) : packColor(0.12, 0.12, 0.14)
            let minimapText = dark ? packColor(0.86, 0.86, 0.86, 0.45) : packColor(0.12, 0.12, 0.14, 0.4)
            let syntax = syntaxColors(dark: dark, text: text, alpha: 1)
            let minimapSyntax = syntaxColors(dark: dark, text: minimapText, alpha: dark ? 0.6 : 0.55)
            return dark ? Theme(background: MTLClearColor(red: 0.118, green: 0.118, blue: 0.133, alpha: 1),
                         text: text, selection: packColor(0.25, 0.36, 0.56),
                         currentLine: packColor(1, 1, 1, 0.05), marked: packColor(0.86, 0.86, 0.86, 0.8),
                         match: packColor(0.85, 0.65, 0.15, 0.35), caret: CGColor(gray: 1, alpha: 1),
                         caretQuad: packColor(1, 1, 1), minimapText: minimapText,
                         lineNumber: packColor(0.86, 0.86, 0.86, 0.38),
                         minimapBox: packColor(1, 1, 1, 0.08), minimapMark: packColor(0.95, 0.75, 0.2, 0.9),
                         syntax: syntax, minimapSyntax: minimapSyntax)
                 : Theme(background: MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1),
                         text: text, selection: packColor(0.70, 0.83, 1.0),
                         currentLine: packColor(0, 0, 0, 0.04), marked: packColor(0.12, 0.12, 0.14, 0.8),
                         match: packColor(1.0, 0.85, 0.2, 0.45), caret: CGColor(gray: 0, alpha: 1),
                         caretQuad: packColor(0, 0, 0), minimapText: minimapText,
                         lineNumber: packColor(0.12, 0.12, 0.14, 0.4),
                         minimapBox: packColor(0, 0, 0, 0.07), minimapMark: packColor(0.9, 0.6, 0.0, 0.9),
                         syntax: syntax, minimapSyntax: minimapSyntax)
        }
    }

    /// Lines longer than this are cut into segments; only segments under the visible columns are shaped.
    /// PLAN 3.4 says 16 KB; Phase 0 measured ~9.6 ms CPU to shape one 16 KB segment (over the 8.3 ms frame),
    /// so segments were 4 KB; Phase 3 measured 1 KB to bring keystroke p99 in a 500 MB line from ~9 ms to
    /// ~2.5 ms (caret x and reshaping are linear in the segment; see docs/phases/phase-3.md).
    static let segmentBytes = 1024
    /// Space between the left edge (or the line-number gutter) and the text.
    static let textPadding: CGFloat = 8
    /// Left edge of the text: the padding, plus the gutter when line numbers are shown.
    var textInset: CGFloat { gutterWidth + Self.textPadding }
    /// Measurement only: render into an offscreen texture and drive scrolling with a timer, for runs where the
    /// window cannot be composited (locked screen). Normal use always presents to the layer.
    static var renderOffscreen = false

    private(set) var document: Document
    var buffer: EditBuffer { document.buffer }
    var tree: PieceTree { document.buffer.tree }

    private let renderer: Renderer
    private let encoder: FrameEncoder
    private(set) var shaper: LineShaper
    /// Backing scale the shaper's pixel-aligned metrics were built for.
    private var shaperScale: CGFloat
    var style: TextStyle { shaper.style }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let caretLayer = CALayer()
    private let scroller = NSScroller()

    // Scroll position: byte offset of the top line's start, pixel offset into it, horizontal offset.
    private(set) var anchor = 0
    private(set) var yOffset: CGFloat = 0
    private(set) var scrollX: CGFloat = 0
    private(set) var rows: [Row] = []

    // Scrolling animation: the display link runs only while scroll events arrive.
    private var displayLink: CADisplayLink?
    private var pendingScroll = CGSize.zero
    private var lastScrollEvent: CFTimeInterval = 0

    // Text input state (EditorView+Input.swift).
    var markedBytes: Range<Int>?
    var cachedInputWindow: TextWindow?
    var cachedInputVersion = -1
    /// Goal x for vertical caret movement.
    var goalX: CGFloat?
    var dragMode = DragMode.text
    /// Background search of Add Next Occurrence / Select All Occurrences.
    var occurrenceTask: Task<Void, Never>?

    /// Syntax highlight kinds of the visible lines (PLAN 3.7), kept across frames while text and tree are unchanged.
    var highlights: HighlightReader?

    /// Search whose matches are highlighted in the visible segments (find bar).
    var findHighlight: TextSearch? { didSet { minimap.invalidate(); needsDisplay = true } }
    /// Highlighting gave up: the pattern hit the interactive match limit.
    var onHighlightTooExpensive: (() -> Void)?
    /// Minimap (PLAN 3.4, a setting, default off).
    var showMinimap = false {
        didSet {
            guard showMinimap != oldValue else { return }
            minimap.invalidate()
            needsLayout = true
            needsDisplay = true
        }
    }
    let minimap = Minimap()
    /// Soft wrap is on for the document shown (`Document.softWrap`); refreshed each frame and on changes.
    var wrapping = false
    var wrapCache: [Int: [Int]] = [:]
    var wrapCacheTree: PieceTree?
    var wrapCacheWidth: CGFloat = 0

    /// Picks up the document's wrap setting; on a change the view re-anchors on a row start.
    func updateWrapping() {
        let w = document.softWrap
        guard w != wrapping else { return }
        wrapping = w
        wrapCache.removeAll()
        if w { scrollX = 0 }
        resnapAnchor()
        rows = []
        needsDisplay = true
    }

    /// Line numbers in a gutter on the left (a setting, default off).
    var showLineNumbers = false {
        didSet {
            guard showLineNumbers != oldValue else { return }
            updateGutter()
            rows = []
            needsDisplay = true
        }
    }
    /// Width of the line-number gutter; zero when line numbers are off.
    private(set) var gutterWidth: CGFloat = 0

    /// Sizes the gutter for the document's line count (at least three digits; grows, never shrinks while the
    /// document is shown, so the text does not jump while typing). Unknown until the line index is ready.
    func updateGutter(reset: Bool = false) {
        guard showLineNumbers else { gutterWidth = 0; return }
        let lines = tree.newlinesKnown ? tree.newlineCount + 1 : 1
        let digits = max(3, String(lines).count)
        let width = (CGFloat(digits) + 1) * style.advance + Self.textPadding
        if reset || width > gutterWidth { gutterWidth = width }
    }
    /// Text or selection changed (status bar, tab dirty dot, window title).
    var onStateChange: (() -> Void)?
    /// The scroll position changed (hot exit records it, PLAN 5).
    var onViewportChange: (() -> Void)?

    // Measurement hooks.
    var onFirstPresent: (@MainActor (CFTimeInterval) -> Void)?
    private var autoScroll: AutoScroll?
    private(set) var lastFrameCPUms: Double = 0

    init?(document: Document) {
        guard let renderer = Renderer.shared else { return nil }
        self.document = document
        self.renderer = renderer
        encoder = FrameEncoder(renderer: renderer)
        shaperScale = NSScreen.main?.backingScaleFactor ?? 2
        shaper = LineShaper.shared(scale: shaperScale)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = Renderer.pixelFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.maximumDrawableCount = 3

        caretLayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        metalLayer.addSublayer(caretLayer)
        startCaretBlink()

        scroller.scrollerStyle = .legacy
        scroller.controlSize = .regular
        scroller.target = self
        scroller.action = #selector(scrollerMoved(_:))
        scroller.isEnabled = true
        addSubview(scroller)

        document.onChange = { [weak self] in self?.documentChanged() }
        document.onHighlightUpdate = { [weak self] in self?.highlightUpdated() }
    }

    /// A background parse landed: repaint with the new tree.
    private func highlightUpdated() {
        minimap.invalidate()
        needsDisplay = true
    }

    /// Per-tab view state, kept by the window while another tab is shown.
    struct ViewState {
        var anchor = 0
        var yOffset: CGFloat = 0
        var scrollX: CGFloat = 0
    }

    var viewState: ViewState { ViewState(anchor: anchor, yOffset: yOffset, scrollX: scrollX) }

    /// Shows another document (tab switch). One editor view per window keeps one drawable pool and glyph cache.
    func setDocument(_ doc: Document, state: ViewState) {
        if markedBytes != nil {
            markedBytes = nil
            inputContext?.discardMarkedText()
        }
        if doc !== document {
            document.onChange = nil
            document.onHighlightUpdate = nil
            document.noteInactive()
            // No shaper purge: the cache is shared by every window (PLAN 3.13) and bounded by its LRU.
        }
        document = doc
        doc.noteActive()
        doc.onChange = { [weak self] in self?.documentChanged() }
        doc.onHighlightUpdate = { [weak self] in self?.highlightUpdated() }
        highlights = nil
        cachedInputWindow = nil
        goalX = nil
        anchor = min(state.anchor, tree.byteCount)
        yOffset = state.yOffset
        scrollX = state.scrollX
        wrapping = doc.softWrap
        wrapCache.removeAll()
        if wrapping { scrollX = 0 }
        resnapAnchor()
        updateGutter(reset: true)
        rows = []
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    /// The text changed outside the view (line index ready, reload).
    private func documentChanged() {
        cachedInputWindow = nil
        resnapAnchor()
        needsDisplay = true
        onStateChange?()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private static var scrollerWidth: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) }
    /// Right edge of the text area (left of the minimap and scroller).
    var textRight: CGFloat { bounds.width - Self.scrollerWidth - minimapWidth }
    var textWidth: CGFloat { textRight - textInset }
    /// Minimap strip width; zero when off or when the view is too narrow for it.
    var minimapWidth: CGFloat { showMinimap && bounds.width > 400 ? Minimap.width : 0 }
    /// Minimap rectangle in view coordinates.
    var minimapRect: NSRect {
        NSRect(x: textRight, y: 0, width: minimapWidth, height: bounds.height)
    }

    // MARK: Geometry

    override func layout() {
        super.layout()
        let w = Self.scrollerWidth
        scroller.frame = NSRect(x: bounds.width - w, y: 0, width: w, height: bounds.height)
        updateDrawableSize()
    }

    /// The editor font changed in Settings.
    func updateFont() {
        let s = LineShaper.shared(scale: shaperScale)
        guard s !== shaper else { return }
        shaper = s
        updateGutter(reset: true)
        rows = []
        cachedInputWindow = nil
        resnapAnchor()
        needsDisplay = true
        onStateChange?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if shaperScale != scale {
            shaperScale = scale
            shaper = LineShaper.shared(scale: scale)
        }
        updateDrawableSize()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// The window is minimized or fully covered (PLAN 3.13): the layer gives back its full-size drawables (a 1×1
    /// frame replaces the last one shown) and nothing is drawn until it shows again, when a frame is drawn at once.
    var isHiddenFromScreen = false {
        didSet {
            guard isHiddenFromScreen != oldValue, !Self.renderOffscreen else { return }
            if isHiddenFromScreen {
                metalLayer.drawableSize = CGSize(width: 1, height: 1)
                _ = encoder.draw([], layer: metalLayer, clear: Theme.current(dark: isDark).background)
            } else {
                updateDrawableSize()
                renderFrame()
            }
        }
    }

    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    private func updateDrawableSize() {
        guard !isHiddenFromScreen || Self.renderOffscreen else { return }
        metalLayer.contentsScale = scale
        caretLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            needsDisplay = true
        }
    }

    // MARK: Layout

    private func snap(_ offset: Int, lineStart: Int) -> Int {
        let t = tree
        return UTF8Util.codePointStart(at: offset, lower: lineStart) { t.byte(at: $0) }
    }

    /// Segments of `[lineStart, lineEnd)` that intersect document x range `[x0, x1]`.
    func segments(lineStart: Int, lineEnd: Int, x0: CGFloat, x1: CGFloat) -> [Segment] {
        let len = lineEnd - lineStart
        if len <= Self.segmentBytes {
            return [Segment(range: lineStart..<lineEnd, x: 0, shaped: shaper.shape(tree.copyBytes(lineStart..<lineEnd)))]
        }
        // Segment k is placed at k * segmentBytes columns: exact for ASCII, which is what giant lines nearly
        // always are (minified JSON/JS, logs). See docs/phases/phase-0.md for the limitation.
        let slot = CGFloat(Self.segmentBytes) * style.advance
        let maxK = (len - 1) / Self.segmentBytes
        let k0 = min(maxK, max(0, Int((x0 / slot).rounded(.down))))
        let k1 = min(maxK, max(k0, Int((x1 / slot).rounded(.down))))
        return (k0...k1).map { k in
            let s = snap(lineStart + k * Self.segmentBytes, lineStart: lineStart)
            let e = k == maxK ? lineEnd : snap(lineStart + (k + 1) * Self.segmentBytes, lineStart: lineStart)
            return Segment(range: s..<e, x: CGFloat(k) * slot, shaped: shaper.shape(tree.copyBytes(s..<e)))
        }
    }

    /// Display end and next line start for the line starting at `lineStart`.
    func lineBounds(_ lineStart: Int) -> (end: Int, next: Int?) {
        let t = tree
        switch t.nextNewline(from: lineStart) {
        case .found(let i):
            let end = (i > lineStart && t.byte(at: i - 1) == 13) ? i - 1 : i
            return (end, i + 1)
        case .boundary, .unknown:
            // Unknown: a giant line before the line index is ready; its end is found once counts exist.
            return (t.byteCount, nil)
        }
    }

    func layoutRows() -> [Row] {
        var out: [Row] = []
        var pos = anchor
        var y = -yOffset
        let x0 = scrollX - style.advance * 8, x1 = scrollX + textWidth + style.advance * 8
        while y < bounds.height {
            let (end, next) = rowExtent(pos)
            var row: Row
            if wrapping, end - pos <= Self.wrapLineLimit, next == end {
                // A wrapped row (not its line's last): shaped as one piece, it fits the width.
                row = Row(lineStart: pos, lineEnd: end, next: next, y: y,
                          segments: [Segment(range: pos..<end, x: 0, shaped: shaper.shape(tree.copyBytes(pos..<end)))])
                row.endsLine = false
            } else {
                row = Row(lineStart: pos, lineEnd: end, next: next, y: y,
                          segments: segments(lineStart: pos, lineEnd: end, x0: max(0, x0), x1: x1))
            }
            if wrapping { row.startsLine = isLineStart(pos) }
            out.append(row)
            guard let next else { break }
            pos = next
            y += style.rowHeight
        }
        return out
    }

    /// Document x of the caret before `offset` in `row` (estimated outside the shaped segments).
    func docX(_ row: Row, _ offset: Int) -> CGFloat { docX(row.segments, lineStart: row.lineStart, offset) }

    func docX(_ segments: [Segment], lineStart: Int, _ offset: Int) -> CGFloat {
        for s in segments where offset >= s.range.lowerBound && offset <= s.range.upperBound {
            return s.x + s.shaped.caretX(offset - s.range.lowerBound)
        }
        return CGFloat(offset - lineStart) * style.advance
    }

    func row(containing offset: Int) -> Row? { rowIndex(containing: offset).map { rows[$0] } }

    /// Binary search over the laid-out rows (many cursors ask per frame).
    func rowIndex(containing offset: Int) -> Int? {
        var lo = 0, hi = rows.count
        while lo < hi {                             // last row starting at or before offset
            let mid = (lo + hi) / 2
            if rows[mid].lineStart <= offset { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0, rows[lo - 1].contains(offset) else { return nil }
        return lo - 1
    }

    /// Document bytes covered by the laid-out rows.
    var visibleByteRange: Range<Int> {
        guard let first = rows.first, let last = rows.last else { return anchor..<anchor }
        return first.lineStart..<(last.next ?? last.lineEnd)
    }

    // MARK: Frame building

    func buildQuads(theme: Theme) -> [Quad] {
        let atlas = renderer.atlas
        updateGutter()
        updateWrapping()
        if wrapping { resnapAnchor() }      // the width may have changed: stay on a row start
        for _ in 0..<2 {
            let generation = atlas.generation
            shaper.beginFrame()
            rows = layoutRows()
            let quads = makeQuads(theme: theme)
            if atlas.generation == generation { return quads }
            // The atlas was cleared mid-frame: glyphs placed earlier are stale, build once more.
        }
        return makeQuads(theme: theme)
    }

    private func makeQuads(theme: Theme) -> [Quad] {
        let s = Float(scale)
        let sc = scale
        let rowH = style.rowHeight
        let left = textInset - scrollX
        var quads: [Quad] = []
        quads.reserveCapacity(rows.count * 80)

        // Selections and current-line highlights of every cursor on screen (sorted, so a binary search finds them).
        let sels = buffer.selections
        var litRow = -1
        var litRows: [Int] = []
        let onScreen = sels.indices(touching: visibleByteRange)
        for i in onScreen {
            let sel = sels.all[i]
            if sel.isEmpty {
                if let k = rowIndex(containing: sel.head), k != litRow {
                    litRow = k
                    litRows.append(k)
                    quads.append(.solid(0, Float(rows[k].y * sc), Float(textRight * sc), Float(rowH * sc), theme.currentLine))
                }
            } else {
                appendRangeQuads(sel.range, color: theme.selection, underline: false, into: &quads)
            }
        }
        if let m = markedBytes { appendRangeQuads(m, color: theme.marked, underline: true, into: &quads) }
        if let find = findHighlight { appendMatchQuads(find, color: theme.match, into: &quads) }
        // Secondary carets are drawn here; the primary caret is the blinking layer (updateCaret).
        if sels.count > 1 {
            for i in onScreen where i != sels.primary {
                let h = sels.all[i].head
                guard let k = rowIndex(containing: h) else { continue }
                let x = textInset + docX(rows[k], h) - scrollX
                guard x >= textInset - 1, x <= textRight else { continue }
                quads.append(.solid(Float((x * sc).rounded()), Float(rows[k].y * sc), 2, Float(rowH * sc), theme.caretQuad))
            }
        }

        let atlas = renderer.atlas
        let fonts = shaper.fonts, colorFonts = shaper.fontIsColor
        let minX = Float(scrollX - style.advance * 4), maxX = Float(scrollX + textWidth + style.advance)
        let reader = highlightReader()
        if let reader, let first = rows.first, let last = rows.last { reader.prepare(first.lineStart..<last.lineEnd) }
        let palette = theme.syntax
        for r in rows {
            let baseline = Float(((r.y + style.baseline) * sc).rounded())
            // Kinds of this line (nil: no highlighting, or a line over the 10 KB limit).
            let lineKinds = reader?.kinds(line: r.lineStart, end: r.lineEnd)
            for seg in r.segments {
                let shaped = seg.shaped
                let segX = Float(seg.x)
                var i = shaped.firstGlyph(atOrAfter: minX - segX)
                while i < shaped.glyphs.count {
                    let g = shaped.glyphs[i]
                    i += 1
                    if g.x + segX > maxX { break }
                    let px = Float(left + seg.x) * s + g.x * s
                    let ix = px.rounded(.down)
                    let phase = UInt8(min(GlyphAtlas.phases - 1, Int((px - ix) * Float(GlyphAtlas.phases))))
                    let e = atlas.entry(.init(font: g.font, glyph: g.glyph, phase: phase, scale: s), font: fonts[Int(g.font)],
                                        isColorFont: colorFonts[Int(g.font)], scale: sc)
                    if e.isEmpty { continue }
                    var color = theme.text
                    if e.isColor {
                        color = packColor(1, 1, 1)
                    } else if let lineKinds {
                        let b = seg.range.lowerBound - r.lineStart + Int(g.byte)
                        if b < lineKinds.count { color = palette[Int(lineKinds[lineKinds.startIndex + b].rawValue)] }
                    }
                    quads.append(Quad(rect: SIMD4(ix + e.left, baseline - e.top, e.width, e.height), uv: e.uv,
                                      color: color, kind: e.isColor ? 2 : 1))
                }
            }
        }
        if gutterWidth > 0 { appendLineNumbers(theme: theme, litRows: litRows, into: &quads) }
        if minimapWidth > 0 {
            // Text quads may run under the minimap: cover the strip, then draw it.
            let r = minimapRect
            quads.append(.solid(Float(r.minX * sc), 0, Float(r.width * sc), Float(r.height * sc), theme.backgroundPacked))
            minimap.appendQuads(self, theme: theme, into: &quads)
        }
        return quads
    }

    /// The line-number gutter: covers text scrolled under it, then draws each row's number right-aligned; the
    /// current line's number in the text color. Nothing until the line index is ready.
    private func appendLineNumbers(theme: Theme, litRows: [Int], into quads: inout [Quad]) {
        let sc = scale, s = Float(sc)
        quads.append(.solid(0, 0, Float(gutterWidth * sc), Float(bounds.height * sc), theme.backgroundPacked))
        for k in litRows {
            quads.append(.solid(0, Float(rows[k].y * sc), Float(gutterWidth * sc), Float(style.rowHeight * sc), theme.currentLine))
        }
        guard tree.newlinesKnown, let first = rows.first else { return }
        let atlas = renderer.atlas
        let right = gutterWidth - style.advance
        var n = tree.newlines(before: first.lineStart) + 1
        for (k, r) in rows.enumerated() {
            defer { if r.endsLine { n += 1 } }
            guard r.startsLine else { continue }   // a wrapped line is numbered on its first row
            let shaped = shaper.shape(Array(String(n).utf8))
            // After shaping: the digits may register a font the frame's text did not use (an empty document).
            let fonts = shaper.fonts, colorFonts = shaper.fontIsColor
            let color = litRows.contains(k) ? theme.text : theme.lineNumber
            let baseline = Float(((r.y + style.baseline) * sc).rounded())
            let x0 = Float(right - shaped.width) * s
            for g in shaped.glyphs {
                let px = x0 + g.x * s
                let ix = px.rounded(.down)
                let phase = UInt8(min(GlyphAtlas.phases - 1, Int((px - ix) * Float(GlyphAtlas.phases))))
                let e = atlas.entry(.init(font: g.font, glyph: g.glyph, phase: phase, scale: s), font: fonts[Int(g.font)],
                                    isColorFont: colorFonts[Int(g.font)], scale: sc)
                if e.isEmpty { continue }
                quads.append(Quad(rect: SIMD4(ix + e.left, baseline - e.top, e.width, e.height), uv: e.uv, color: color, kind: 1))
            }
        }
    }

    /// The highlight reader for this frame: the document's highlighter brought up to the current text.
    func highlightReader() -> HighlightReader? {
        guard let h = document.highlighter else { highlights = nil; return nil }
        h.update(tree)
        let reader = HighlightReader.current(highlights, for: h)
        highlights = reader
        return reader
    }

    private func appendRangeQuads(_ range: Range<Int>, color: UInt32, underline: Bool, into quads: inout [Quad]) {
        let sc = scale
        for r in rows {
            let lineLimit = r.next ?? r.lineEnd
            guard range.lowerBound <= lineLimit, range.upperBound >= r.lineStart else { continue }
            if range.lowerBound == lineLimit && r.next != nil { continue }
            let a = max(range.lowerBound, r.lineStart), b = min(range.upperBound, r.lineEnd)
            var x0 = docX(r, a), x1 = docX(r, max(a, b))
            if range.upperBound > r.lineEnd && r.next != nil && r.endsLine && !underline { x1 += style.advance }  // newline selected
            x0 = max(x0, scrollX - 2); x1 = min(x1, scrollX + textWidth + style.advance)
            guard x1 > x0 else { continue }
            let vx = (textInset + x0 - scrollX) * sc
            if underline {
                quads.append(.solid(Float(vx), Float(((r.y + style.baseline + 2) * sc).rounded()), Float((x1 - x0) * sc),
                                    Float(max(1, sc.rounded())), color))
            } else {
                quads.append(.solid(Float(vx), Float(r.y * sc), Float((x1 - x0) * sc), Float(style.rowHeight * sc), color))
            }
        }
    }

    /// Matches inside the shaped segments only (PLAN 3.8: highlights for visible lines only), so giant lines cost
    /// no more than their visible part.
    private func appendMatchQuads(_ find: TextSearch, color: UInt32, into quads: inout [Quad]) {
        // A literal match may start before the segment it shows in; regex matches are taken from their start.
        var back = 0
        if case .literal(let lit) = find.engine { back = lit.needle.count - 1 }
        var ranges: [Range<Int>] = []
        for r in rows {
            for seg in r.segments { ranges.append(max(r.lineStart, seg.range.lowerBound - back)..<seg.range.upperBound) }
        }
        guard let found = find.matches(in: tree, ranges: ranges) else {
            // Too expensive to highlight on every frame (PLAN 3.8 limits): stop highlighting.
            DispatchQueue.main.async { [weak self] in self?.onHighlightTooExpensive?() }
            return
        }
        var drawnEnd = Int.min      // a match straddling two segments is found from both; draw it once
        for ms in found {
            for m in ms where m.lowerBound >= drawnEnd && !m.isEmpty {
                appendRangeQuads(m, color: color, underline: false, into: &quads)
                drawnEnd = m.upperBound
            }
        }
    }

    private func updateCaret(theme: Theme) {
        let sel = buffer.selection
        guard let r = row(containing: sel.head), window?.firstResponder === self || markedBytes != nil else {
            caretLayer.isHidden = true
            return
        }
        let x = textInset + docX(r, sel.head) - scrollX
        caretLayer.isHidden = x < textInset - 1 || x > textRight
        caretLayer.backgroundColor = theme.caret
        // Two device pixels wide, pixel aligned.
        caretLayer.frame = CGRect(x: (x * scale).rounded() / scale, y: r.y, width: 2 / scale, height: style.rowHeight)
    }

    /// Blinking is a Core Animation opacity animation on the caret layer: the render server runs it,
    /// so blinking encodes no frames and wakes no timers (PLAN 3.4, 3.12 "idle means idle").
    func startCaretBlink() {
        caretLayer.removeAnimation(forKey: "blink")
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = [1, 1, 0, 0]
        a.keyTimes = [0, 0.5, 0.5, 1]
        a.duration = 1.0
        a.repeatCount = .infinity
        a.beginTime = CACurrentMediaTime() + 0.5
        a.fillMode = .backwards
        caretLayer.add(a, forKey: "blink")
    }

    // MARK: Drawing

    override func updateLayer() { drawIfVisible() }

    /// The view's dirty flag follows its CAMetalLayer, which ignores display requests: `needsDisplay = true` reads
    /// back false and AppKit never calls `updateLayer` on screen. So marking the view dirty schedules the frame
    /// itself: one per run-loop pass, however often it is marked.
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue { scheduleFrame() }
        }
    }
    private var frameScheduled = false

    private func scheduleFrame() {
        guard !frameScheduled else { return }
        frameScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameScheduled = false
            self.drawIfVisible()
        }
    }

    private func drawIfVisible() {
        // Hidden: drawn when it shows again (isHiddenFromScreen).
        if !isHiddenFromScreen || Self.renderOffscreen { renderFrame() }
    }

    /// Frames encoded by every editor view since launch (idle check, PLAN 7: no frames when idle).
    static var framesEncoded = 0

    func renderFrame() {
        let start = Perf.now()
        let state = Perf.signposter.beginInterval("Frame")
        let theme = Theme.current(dark: isDark)
        let quads = buildQuads(theme: theme)
        updateCaret(theme: theme)
        updateScroller()

        var completed: (@Sendable (Double) -> Void)?
        if let collector = autoScroll?.gpu { completed = { collector.add($0) } }
        var presented: (@Sendable (CFTimeInterval) -> Void)?
        if let first = onFirstPresent { presented = { t in Task { @MainActor in first(t) } } }
        let drew = encoder.draw(quads, layer: metalLayer, offscreen: Self.renderOffscreen, clear: theme.background,
                                completed: completed, shown: presented)
        if drew {
            onFirstPresent = nil   // otherwise the next frame retries
            Self.framesEncoded += 1
        }
        lastFrameCPUms = (Perf.now() - start) * 1000
        scheduleMemoryRelief()
        Perf.signposter.endInterval("Frame", state)
        autoScroll?.cpu.append(lastFrameCPUms)
    }

    /// Frames churn short-lived buffers (shaping, quads); once drawing has been idle for 2 s, free malloc pages
    /// go back to the system so idle footprint stays low. One-shot, re-armed by the next frame burst.
    private static var reliefPending = false
    private func scheduleMemoryRelief() {
        guard !Self.reliefPending else { return }
        Self.reliefPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            Self.reliefPending = false
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    // MARK: Scrolling

    override func scrollWheel(with event: NSEvent) {
        var dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas { dx *= style.rowHeight * 3; dy *= style.rowHeight * 3 }
        pendingScroll.width -= dx
        pendingScroll.height -= dy
        lastScrollEvent = Perf.now()
        startDisplayLink()
    }

    private var offscreenTimer: Timer?

    private func startDisplayLink() {
        if Self.renderOffscreen {
            guard offscreenTimer == nil else { return }
            offscreenTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            return
        }
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) { tick() }

    private func tick() {
        if var auto = autoScroll {
            pendingScroll.width += auto.dx
            pendingScroll.height += auto.dy
            auto.remaining -= 1
            autoScroll = auto
        }
        if pendingScroll != .zero {
            scroll(by: pendingScroll)
            pendingScroll = .zero
            renderFrame()
            inputContext?.invalidateCharacterCoordinates()
        }
        if let auto = autoScroll, auto.remaining <= 0 {
            autoScroll = nil
            auto.finish()
        }
        if autoScroll == nil && Perf.now() - lastScrollEvent > 0.25 {
            displayLink?.invalidate()
            displayLink = nil
            offscreenTimer?.invalidate()
            offscreenTimer = nil
        }
    }

    /// Moves the byte anchor by whole lines and keeps the remainder as pixel offset.
    func scroll(by delta: CGSize) {
        let rowH = style.rowHeight
        var y = yOffset + delta.height
        while y >= rowH {
            guard let next = rowExtent(anchor).next else { y = min(y, rowH - 1); break }
            anchor = next
            y -= rowH
        }
        while y < 0 {
            guard let prev = rowStart(before: anchor) else { y = 0; break }
            anchor = prev
            y += rowH
        }
        yOffset = max(0, y)
        let maxX = wrapping ? 0 : max(0, maxVisibleLineWidth() - textWidth / 2)
        scrollX = min(max(0, scrollX + delta.width), maxX)
        onViewportChange?()
    }

    /// Scrolls so `offset`'s line is about in the middle of the view (go to line, minimap clicks).
    func center(offset: Int) {
        scrollTo(offset: offset)
        scroll(by: CGSize(width: 0, height: -(bounds.height / 2 - style.rowHeight / 2).rounded(.down)))
        needsDisplay = true
    }

    /// Widest visible line, estimated from its byte length for unshaped (long) lines.
    private func maxVisibleLineWidth() -> CGFloat {
        rows.reduce(0) { m, r in
            let est = CGFloat(r.lineEnd - r.lineStart) * style.advance
            let shaped = r.segments.count == 1 && r.segments[0].x == 0 ? r.segments[0].shaped.width : est
            return max(m, max(est, shaped))
        }
    }

    /// Top of the document at `offset`'s line (byte-fraction jumps and go-to-offset).
    func scrollTo(offset: Int) {
        let o = min(max(0, offset), tree.byteCount)
        anchor = rowStart(containing: o) ?? snap(o, lineStart: 0)
        yOffset = 0
        needsDisplay = true
        onViewportChange?()
    }

    private func updateScroller() {
        let total = max(1, tree.byteCount)
        let visibleEnd = rows.last.map { $0.next ?? $0.lineEnd } ?? anchor
        // Byte fraction; switches to line fraction once the line index exists (Phase 3 refinement).
        scroller.knobProportion = CGFloat(min(1, max(0.02, Double(visibleEnd - anchor) / Double(total))))
        scroller.doubleValue = Double(anchor) / Double(total)
        // Hidden while the whole document fits: scrolled to the top and its last line on screen. Its strip stays
        // reserved, so the text does not move when it appears.
        let fits = anchor == 0 && yOffset == 0 && rows.last.map { $0.next == nil && $0.y + style.rowHeight <= bounds.height } ?? true
        if scroller.isHidden != fits { scroller.isHidden = fits }
    }

    @objc private func scrollerMoved(_ s: NSScroller) {
        switch s.hitPart {
        case .knob, .knobSlot:
            scrollTo(offset: Int(s.doubleValue * Double(tree.byteCount)))
        case .decrementPage:
            scroll(by: CGSize(width: 0, height: -bounds.height * 0.9)); needsDisplay = true
        case .incrementPage:
            scroll(by: CGSize(width: 0, height: bounds.height * 0.9)); needsDisplay = true
        default: break
        }
    }

    /// After an edit before the anchor (for example typing at the end of the line just above the view) the anchor
    /// can sit inside a line or past the end; move it back to the start of its line.
    func resnapAnchor() {
        let a = min(anchor, tree.byteCount)
        anchor = rowStart(containing: a) ?? a
    }

    /// Scrolls so the caret is visible.
    func revealCaret() {
        let head = buffer.selection.head
        let rowH = style.rowHeight
        let visibleRows = max(1, Int((bounds.height / rowH).rounded(.down)))
        var moved = true
        if head < anchor || (head == anchor && yOffset > 0) {
            anchor = rowStart(containing: head) ?? head
            yOffset = 0
        } else {
            rows = layoutRows()
            moved = row(containing: head).map { $0.y + rowH > bounds.height } ?? true
            if moved {
                // Put the caret line on the last fully visible row.
                var start = rowStart(containing: head) ?? head
                for _ in 0..<(visibleRows - 1) {
                    guard let prev = rowStart(before: start) else { break }
                    start = prev
                }
                anchor = start
                yOffset = 0
            }
        }
        if moved { rows = layoutRows() }
        if !wrapping, let r = row(containing: head) {
            let x = docX(r, head)
            if x < scrollX { scrollX = max(0, x - textWidth / 4) }
            else if x > scrollX + textWidth - style.advance * 2 { scrollX = x - textWidth * 3 / 4 }
        }
        needsDisplay = true
    }

    // MARK: Measurement support (Bench.swift)

    final class TimeCollector: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [Double]())
        func add(_ v: Double) { lock.withLock { $0.append(v) } }
        var values: [Double] { lock.withLock { $0 } }
    }

    struct AutoScroll {
        var dx: CGFloat
        var dy: CGFloat
        var remaining: Int
        var cpu: [Double] = []
        let gpu = TimeCollector()
        let completion: ([Double], TimeCollector) -> Void
        func finish() { completion(cpu, gpu) }
    }

    /// Scrolls by (dx, dy) points on each display-link frame for `frames` frames, then reports CPU frame times.
    func runAutoScroll(dx: CGFloat, dy: CGFloat, frames: Int, completion: @escaping ([Double], TimeCollector) -> Void) {
        autoScroll = AutoScroll(dx: dx, dy: dy, remaining: frames, completion: completion)
        startDisplayLink()
    }

    func purgeCaches() {
        shaper.purge()
        minimap.invalidate()
        highlights = nil
    }
}
