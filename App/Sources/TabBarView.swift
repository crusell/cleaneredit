import AppKit

/// Minimal custom tab bar (PLAN 3.10): dirty dot, close button, drag to reorder, overflow menu. Drawn on the
/// system header material so the macOS 26 appearance comes from the system. Tabs drag to other windows' tab bars
/// and out of the window into a new one (PLAN 3.13): a drag that leaves the bar vertically becomes a dragging
/// session carrying the tab's id.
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
    /// The id of tab `i` if it can leave the window (drag to another window or out), else nil.
    var draggableID: ((Int) -> String?)?
    /// A tab (by id, from any window) was dropped at insertion index `i` of this bar.
    var onDropTab: ((String, Int) -> Void)?
    /// A tab dragged out of this bar was dropped where no tab bar took it: screen point of the drop.
    var onTearOff: ((String, NSPoint) -> Void)?

    static let tabType = NSPasteboard.PasteboardType("org.cleaneredit.tab")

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

    /// Insertion index (0...items.count) for a drop at strip x.
    func insertionIndex(at x: CGFloat) -> Int {
        guard tabWidth > 0 else { return items.count }
        return min(max(0, visible.lowerBound + Int((max(0, x) / tabWidth).rounded())), items.count)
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
private final class TabStrip: NSView, NSDraggingSource {
    weak var bar: TabBarView?
    /// Insertion point shown while another tab is dragged over the bar.
    private var dropIndex: Int? { didSet { if dropIndex != oldValue { needsDisplay = true } } }
    private var hover: Int?
    private var hoverClose = false
    private var dragging: Int?
    private var dragStartX: CGFloat = 0
    private var pressedClose: Int?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([TabBarView.tabType])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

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
        if let d = dropIndex {
            let x = CGFloat(d - bar.visible.lowerBound) * bar.tabWidth
            NSColor.controlAccentColor.setFill()
            NSRect(x: min(max(0, x - 1), bounds.width - 2), y: 3, width: 2, height: bounds.height - 6).fill()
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
        guard let bar, let from = dragging else { return }
        let p = point(event)
        // Leaving the bar vertically: the tab can go to another window or out into a new one.
        if p.y < -12 || p.y > bounds.height + 12, let id = bar.draggableID?(from) {
            dragging = nil
            beginTabDrag(from, id: id, event: event)
            return
        }
        guard abs(p.x - dragStartX) > 4 else { return }
        let x = min(max(0, p.x), bounds.width - 1)
        guard let to = bar.tab(at: x), to != from else { return }
        bar.onMove?(from, to)
        dragging = to
    }

    // MARK: Dragging tabs between windows (PLAN 3.13)

    private func beginTabDrag(_ i: Int, id: String, event: NSEvent) {
        guard let bar else { return }
        let item = NSPasteboardItem()
        item.setString(id, forType: TabBarView.tabType)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let r = bar.rect(forTab: i).intersection(bounds)
        let image = NSImage(size: r.size)
        if let rep = bitmapImageRepForCachingDisplay(in: r) {
            cacheDisplay(in: r, to: rep)
            image.addRepresentation(rep)
        }
        drag.setDraggingFrame(r, contents: image)
        hover = nil
        beginDraggingSession(with: [drag], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // No tab bar took it: the tab becomes a new window where it was dropped.
        guard operation == [], let bar,
              let id = session.draggingPasteboard.string(forType: TabBarView.tabType) else { return }
        bar.onTearOff?(id, screenPoint)
    }

    private func dropOperation(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let bar, bar.onDropTab != nil, info.draggingPasteboard.string(forType: TabBarView.tabType) != nil else {
            dropIndex = nil
            return []
        }
        dropIndex = bar.insertionIndex(at: convert(info.draggingLocation, from: nil).x)
        return .move
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropIndex = nil }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropIndex = nil }
        guard let bar, let id = sender.draggingPasteboard.string(forType: TabBarView.tabType) else { return false }
        bar.onDropTab?(id, bar.insertionIndex(at: convert(sender.draggingLocation, from: nil).x))
        return true
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragging = nil; pressedClose = nil }
        guard let bar, let i = pressedClose, bar.closeHitTest(i, point(event)) else { return }
        bar.onClose?(i)
        updateHover(point(event))
    }
}

// MARK: Accessibility (PLAN 3.6)

/// The bar is a tab group; each tab is a radio button VoiceOver can press (select) or close (custom action).
extension TabBarView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .tabGroup }
    override func accessibilityLabel() -> String? { "Tabs" }

    override func accessibilityChildren() -> [Any]? {
        var children: [Any] = accessibilityTabs() ?? []
        if !overflowButton.isHidden { children.append(overflowButton) }
        return children
    }

    override func accessibilityTabs() -> [Any]? { items.indices.map { TabElement(bar: self, index: $0) } }
}

/// One tab for accessibility. Made fresh on each query; equal elements compare equal, so VoiceOver keeps its place.
/// AppKit calls these on the main thread.
final class TabElement: NSAccessibilityElement {
    weak var bar: TabBarView?
    let index: Int

    @MainActor init(bar: TabBarView, index: Int) {
        self.bar = bar
        self.index = index
        super.init()
        setAccessibilityParent(bar)
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let o = object as? TabElement else { return false }
        return o.bar === bar && o.index == index
    }

    override var hash: Int { index }

    private func onBar<T: Sendable>(_ f: @MainActor (TabBarView) -> T?) -> T? {
        let b = bar, i = index
        return MainActor.assumeIsolated { b.flatMap { i < $0.items.count ? f($0) : nil } }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityRoleDescription() -> String? { "tab" }
    override func accessibilityLabel() -> String? {
        onBar { [index] b in b.items[index].title + (b.items[index].isDirty ? ", edited" : "") }
    }
    override func accessibilityHelp() -> String? { onBar { [index] b in b.items[index].toolTip } }
    override func accessibilityValue() -> Any? { NSNumber(value: isAccessibilitySelected()) }
    override func isAccessibilitySelected() -> Bool { onBar { [index] b in b.activeIndex == index } ?? false }

    override func accessibilityFrame() -> NSRect {
        onBar { [index] b in
            b.visible.contains(index) ? NSAccessibility.screenRect(fromView: b, rect: b.rect(forTab: index)) : nil
        } ?? .zero
    }

    override func accessibilityPerformPress() -> Bool {
        onBar { [index] b in b.onSelect?(index); return true } ?? false
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(name: "Close Tab") { [weak self] in
            self?.onBar { [index = self?.index ?? 0] b in b.onClose?(index); return true } ?? false
        }]
    }
}
