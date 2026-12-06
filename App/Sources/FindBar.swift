import AppKit

/// Find and replace bar (PLAN 3.8). Return finds the next match, Shift-Return the previous one, Option-Return
/// selects every match; Escape closes. The replace row is shown by Find and Replace. The window controller runs the
/// searches.
@MainActor
final class FindBar: NSView, NSSearchFieldDelegate {
    static let rowHeight: CGFloat = 32
    var height: CGFloat { isReplaceVisible ? Self.rowHeight * 2 - 4 : Self.rowHeight }

    let field = NSSearchField()
    let replaceField = NSTextField()
    let caseButton = NSButton(title: "Aa", target: nil, action: nil)
    let regexButton = NSButton(title: ".*", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)
    let replaceButton = NSButton(title: "Replace", target: nil, action: nil)
    let replaceAllButton = NSButton(title: "All", target: nil, action: nil)
    private let background = NSVisualEffectView()

    var onChange: (() -> Void)?
    var onFind: ((_ forward: Bool) -> Void)?
    var onSelectAll: (() -> Void)?
    var onReplace: (() -> Void)?
    var onReplaceAll: (() -> Void)?
    var onClose: (() -> Void)?
    /// The replace row was shown or hidden (the window lays out again).
    var onLayoutChange: (() -> Void)?

    var caseSensitive: Bool { caseButton.state == .on }
    var isRegex: Bool { regexButton.state == .on }
    private(set) var isReplaceVisible = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.material = .headerView
        background.blendingMode = .withinWindow
        addSubview(background)

        field.placeholderString = "Find"
        field.delegate = self       // controlTextDidChange runs the search; no action too, or each keystroke searches twice
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell?.target = self
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell?.action = #selector(clearField(_:))
        replaceField.placeholderString = "Replace"
        replaceField.delegate = self
        replaceField.isHidden = true

        for (b, tip) in [(caseButton, "Match Case"), (regexButton, "Regular Expression")] {
            b.setButtonType(.pushOnPushOff)
            b.bezelStyle = .accessoryBarAction
            b.toolTip = tip
            b.target = self
            b.action = #selector(fieldChanged(_:))
        }

        for (b, symbol, tip) in [(previousButton, "chevron.up", "Previous Match"), (nextButton, "chevron.down", "Next Match")] {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.bezelStyle = .accessoryBarAction
            b.toolTip = tip
            b.target = self
        }
        previousButton.action = #selector(previous(_:))
        nextButton.action = #selector(next(_:))
        for (b, action) in [(doneButton, #selector(done(_:))), (replaceButton, #selector(replace(_:))),
                            (replaceAllButton, #selector(replaceAll(_:)))] {
            b.bezelStyle = .accessoryBarAction
            b.target = self
            b.action = action
        }
        replaceButton.toolTip = "Replace the selected match and find the next one"
        replaceAllButton.toolTip = "Replace All (one undo step; press again to cancel)"
        replaceButton.isHidden = true
        replaceAllButton.isHidden = true

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        countLabel.lineBreakMode = .byTruncatingHead
        for v in [field, caseButton, regexButton, countLabel, previousButton, nextButton, doneButton, replaceField,
                  replaceButton, replaceAllButton] as [NSView] { addSubview(v) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setReplaceVisible(_ visible: Bool) {
        guard visible != isReplaceVisible else { return }
        isReplaceVisible = visible
        for v in [replaceField, replaceButton, replaceAllButton] as [NSView] { v.isHidden = !visible }
        needsLayout = true
        onLayoutChange?()
    }

    override func layout() {
        super.layout()
        background.frame = bounds
        let h: CGFloat = 22
        var y = bounds.height - Self.rowHeight + (Self.rowHeight - h) / 2
        var x = bounds.width - 8
        func place(_ v: NSView, _ w: CGFloat) { x -= w; v.frame = NSRect(x: x, y: y, width: w, height: h); x -= 4 }
        place(doneButton, 56)
        place(nextButton, 26)
        place(previousButton, 26)
        place(regexButton, 30)
        place(caseButton, 34)
        place(countLabel, 150)
        field.frame = NSRect(x: 8, y: y, width: max(120, x - 8), height: h)
        guard isReplaceVisible else { return }
        y -= Self.rowHeight - 4
        x = bounds.width - 8
        place(replaceAllButton, 56)
        place(replaceButton, 72)
        replaceField.frame = NSRect(x: 8, y: y, width: max(120, x - 8), height: h)
    }

    @objc private func fieldChanged(_ sender: Any?) { onChange?() }
    @objc private func clearField(_ sender: Any?) { field.stringValue = ""; onChange?() }
    @objc private func previous(_ sender: Any?) { onFind?(false) }
    @objc private func next(_ sender: Any?) { onFind?(true) }
    @objc private func done(_ sender: Any?) { onClose?() }
    @objc private func replace(_ sender: Any?) { onReplace?() }
    @objc private func replaceAll(_ sender: Any?) { onReplaceAll?() }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === field { onChange?() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if control === replaceField { onReplace?(); return true }
            if flags.contains(.option) { onSelectAll?() } else { onFind?(!flags.contains(.shift)) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
