import AppKit

/// Status bar (PLAN 3.10): line/column and selection on the left; line endings, encoding and file state on the right.
@MainActor
final class StatusBarView: NSView {
    static let height: CGFloat = 22

    private let background = NSVisualEffectView()
    let left = NSTextField(labelWithString: "")
    let right = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.material = .headerView
        background.blendingMode = .withinWindow
        addSubview(background)
        for label in [left, right] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        right.alignment = .right
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        background.frame = bounds
        let h: CGFloat = 15
        let y = (bounds.height - h) / 2
        let half = bounds.width / 2
        left.frame = NSRect(x: 10, y: y, width: half - 10, height: h)
        right.frame = NSRect(x: half, y: y, width: half - 10, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {}

    func update(left l: String, right r: String) {
        if left.stringValue != l { left.stringValue = l }
        if right.stringValue != r { right.stringValue = r }
    }
}
