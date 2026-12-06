import AppKit

/// Minimal custom tab bar (PLAN 3.10): dirty dot, close button, drag to reorder, overflow menu. Drawn on the
/// system header material so the macOS 26 appearance comes from the system.
@MainActor
final class TabBarView: NSView {
    struct Item: Equatable {
        var title: String
        var isDirty: Bool
        var toolTip: String?
    }

    static let height: CGFloat = 30
    static let minTabWidth: CGFloat = 110
    static let maxTabWidth: CGFloat = 230
    private static let overflowWidth: CGFloat = 28

    var items: [Item] = [] { didSet { if items != oldValue { relayout() } } }
    var activeIndex: Int? { didSet { if activeIndex != oldValue { relayout() } } }

    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onMove: ((Int, Int) -> Void)?

    private let background = NSVisualEffectView()
    private let strip = TabStrip()
    private let overflowButton = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.material = .headerView
        background.blendingMode = .withinWindow
        background.state = .followsWindowActiveState
        addSubview(background)
        strip.bar = self
        addSubview(strip)
        overflowButton.bezelStyle = .accessoryBarAction
        overflowButton.isBordered = false
        overflowButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "All Tabs")
        overflowButton.target = self
        overflowButton.action = #selector(showOverflow(_:))
        overflowButton.toolTip = "All Tabs"
        addSubview(overflowButton)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        background.frame = bounds
        relayout()
    }

    // MARK: Geometry

    /// Indices shown in the strip (all, or a run that contains the active tab when they do not fit).
    private(set) var visible: Range<Int> = 0..<0
    private(set) var tabWidth: CGFloat = maxTabWidth

    private func relayout() {
        let n = items.count
        var available = bounds.width
        let fitting = max(1, Int(available / Self.minTabWidth))
        if n > fitting {
            available -= Self.overflowWidth
            let count = max(1, Int(available / Self.minTabWidth))
            let active = activeIndex ?? 0
            var lo = visible.lowerBound
            if active < lo { lo = active }
            if active >= lo + count { lo = active - count + 1 }
            lo = min(max(0, lo), n - count)
            visible = lo..<(lo + count)
            tabWidth = available / CGFloat(count)
            overflowButton.isHidden = false
        } else {
            visible = 0..<n
            tabWidth = n == 0 ? Self.maxTabWidth : min(Self.maxTabWidth, available / CGFloat(n))
            overflowButton.isHidden = true
        }
        strip.frame = NSRect(x: 0, y: 0, width: available, height: bounds.height)
        overflowButton.frame = NSRect(x: bounds.width - Self.overflowWidth, y: 0, width: Self.overflowWidth, height: bounds.height)
        strip.needsDisplay = true
        strip.updateTrackingAreas()
    }

    func rect(forTab i: Int) -> NSRect {
        NSRect(x: CGFloat(i - visible.lowerBound) * tabWidth, y: 0, width: tabWidth, height: bounds.height)
    }

    func tab(at x: CGFloat) -> Int? {
        guard tabWidth > 0, x >= 0 else { return nil }
        let i = visible.lowerBound + Int(x / tabWidth)
        return visible.contains(i) ? i : nil
    }

    func closeRect(forTab i: Int) -> NSRect {
        let r = rect(forTab: i)
        return NSRect(x: r.maxX - 24, y: r.midY - 8, width: 16, height: 16)
    }

    /// Close button hit area, slightly larger than the drawn button.
    func closeHitTest(_ i: Int, _ p: NSPoint) -> Bool { closeRect(forTab: i).insetBy(dx: -2, dy: -2).contains(p) }

    @objc private func showOverflow(_ sender: NSButton) {
        let menu = NSMenu()
        for (i, item) in items.enumerated() {
            let mi = menu.addItem(withTitle: (item.isDirty ? "• " : "") + item.title, action: #selector(overflowPicked(_:)), keyEquivalent: "")
            mi.tag = i
            mi.target = self
            mi.state = i == activeIndex ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    @objc private func overflowPicked(_ sender: NSMenuItem) { onSelect?(sender.tag) }
}

/// Draws the visible tabs and handles clicks, hover and dragging.
@MainActor
private final class TabStrip: NSView {
    weak var bar: TabBarView?
    private var hover: Int?
    private var hoverClose = false
    private var dragging: Int?
    private var dragStartX: CGFloat = 0
    private var pressedClose: Int?

    override var isFlipped: Bool { true }

    private static let titleStyle: NSParagraphStyle = {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        para.alignment = .center
        return para
    }()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let bar else { return }
        let separator = NSColor.separatorColor
        for i in bar.visible {
            let item = bar.items[i]
            let r = bar.rect(forTab: i)
            let active = i == bar.activeIndex
            if active {
                NSColor.textBackgroundColor.setFill()
                r.fill()
            } else if i == hover {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                r.fill()
            }
            separator.setFill()
            NSRect(x: r.maxX - 1, y: r.minY + 6, width: 1, height: r.height - 12).fill()

            let close = bar.closeRect(forTab: i)
            let font = NSFont.systemFont(ofSize: 12, weight: active ? .medium : .regular)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .paragraphStyle: Self.titleStyle,
                .foregroundColor: active ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ]
            let titleRect = NSRect(x: r.minX + 26, y: r.midY - 8, width: r.width - 52, height: 17)
            (item.title as NSString).draw(in: titleRect, withAttributes: attrs)

            if i == hover {
                if hoverClose {
                    NSColor.labelColor.withAlphaComponent(0.12).setFill()
                    NSBezierPath(roundedRect: close, xRadius: 4, yRadius: 4).fill()
                }
                drawCross(in: close)
            } else if item.isDirty {
                NSColor.secondaryLabelColor.setFill()
                NSBezierPath(ovalIn: close.insetBy(dx: 4, dy: 4)).fill()
            }
        }
    }

    private func drawCross(in r: NSRect) {
        let p = NSBezierPath()
        let k = r.insetBy(dx: 4.5, dy: 4.5)
        p.move(to: NSPoint(x: k.minX, y: k.minY)); p.line(to: NSPoint(x: k.maxX, y: k.maxY))
        p.move(to: NSPoint(x: k.maxX, y: k.minY)); p.line(to: NSPoint(x: k.minX, y: k.maxY))
        p.lineWidth = 1.3
        NSColor.secondaryLabelColor.setStroke()
        p.stroke()
    }

    private func point(_ e: NSEvent) -> NSPoint { convert(e.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { updateHover(point(event)) }
    override func mouseExited(with event: NSEvent) { hover = nil; hoverClose = false; needsDisplay = true }

    private func updateHover(_ p: NSPoint) {
        guard let bar else { return }
        let h = bar.tab(at: p.x)
        let c = h.map { bar.closeHitTest($0, p) } ?? false
        if h != hover || c != hoverClose { hover = h; hoverClose = c; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        guard let bar, let i = bar.tab(at: point(event).x) else { return }
        if bar.closeHitTest(i, point(event)) {
            pressedClose = i
            return
        }
        if event.buttonNumber == 2 { bar.onClose?(i); return }
        dragging = i
        dragStartX = point(event).x
        bar.onSelect?(i)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let bar, let i = bar.tab(at: point(event).x) { bar.onClose?(i) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let bar, let from = dragging, abs(point(event).x - dragStartX) > 4 else { return }
        let x = min(max(0, point(event).x), bounds.width - 1)
        guard let to = bar.tab(at: x), to != from else { return }
        bar.onMove?(from, to)
        dragging = to
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragging = nil; pressedClose = nil }
        guard let bar, let i = pressedClose, bar.closeHitTest(i, point(event)) else { return }
        bar.onClose?(i)
        updateHover(point(event))
    }
}
