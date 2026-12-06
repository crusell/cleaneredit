import AppKit

/// Literal find bar (PLAN 3.8; regex and replace are Phase 4). Return finds the next match, Shift-Return the
/// previous one, Escape closes. The window controller runs the searches.
@MainActor
final class FindBar: NSView, NSSearchFieldDelegate {
    static let height: CGFloat = 32

    let field = NSSearchField()
    let caseButton = NSButton(title: "Aa", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)
    private let background = NSVisualEffectView()

    var onChange: (() -> Void)?
    var onFind: ((_ forward: Bool) -> Void)?
    var onClose: (() -> Void)?

    var caseSensitive: Bool { caseButton.state == .on }

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.material = .headerView
        background.blendingMode = .withinWindow
        addSubview(background)

        field.placeholderString = "Find"
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self
        field.action = #selector(fieldChanged(_:))
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell?.target = self
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell?.action = #selector(clearField(_:))

        caseButton.setButtonType(.pushOnPushOff)
        caseButton.bezelStyle = .accessoryBarAction
        caseButton.toolTip = "Match Case"
        caseButton.target = self
        caseButton.action = #selector(fieldChanged(_:))

        for (b, symbol, tip) in [(previousButton, "chevron.up", "Previous Match"), (nextButton, "chevron.down", "Next Match")] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.bezelStyle = .accessoryBarAction
            b.toolTip = tip
            b.target = self
        }
        previousButton.action = #selector(previous(_:))
        nextButton.action = #selector(next(_:))
        doneButton.bezelStyle = .accessoryBarAction
        doneButton.target = self
        doneButton.action = #selector(done(_:))

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        for v in [field, caseButton, countLabel, previousButton, nextButton, doneButton] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        background.frame = bounds
        let h: CGFloat = 22, y = (bounds.height - h) / 2
        var x = bounds.width - 8
        func place(_ v: NSView, _ w: CGFloat) { x -= w; v.frame = NSRect(x: x, y: y, width: w, height: h); x -= 4 }
        place(doneButton, 56)
        place(nextButton, 26)
        place(previousButton, 26)
        place(caseButton, 34)
        place(countLabel, 110)
        field.frame = NSRect(x: 8, y: y, width: max(120, x - 8), height: h)
    }

    @objc private func fieldChanged(_ sender: Any?) { onChange?() }
    @objc private func clearField(_ sender: Any?) { field.stringValue = ""; onChange?() }
    @objc private func previous(_ sender: Any?) { onFind?(false) }
    @objc private func next(_ sender: Any?) { onFind?(true) }
    @objc private func done(_ sender: Any?) { onClose?() }

    func controlTextDidChange(_ obj: Notification) { onChange?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onFind?(!(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false))
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
