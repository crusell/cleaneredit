import AppKit

/// Settings (⌘,), PLAN 9. AppKit rather than SwiftUI: SwiftUI is allowed here (PLAN 3.10), but linking it loads it
/// at every launch, and four small panes do not need it. Built on first open, released when closed.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Sparkle's "check automatically" setting, when an updater runs (Distribution builds with a feed).
    struct UpdateSetting {
        var get: () -> Bool
        var set: (Bool) -> Void
    }

    let tabs = NSTabViewController()
    var onClose: (() -> Void)?

    init(updates: UpdateSetting?) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        tabs.tabStyle = .toolbar
        tabs.addTabViewItem(Self.item("General", "gearshape", GeneralPane(updates: updates)))
        tabs.addTabViewItem(Self.item("Editor", "character.cursor.ibeam", EditorPane()))
        tabs.addTabViewItem(Self.item("Folders", "folder", FoldersPane()))
        tabs.addTabViewItem(Self.item("Acknowledgements", "doc.text", AcknowledgementsPane()))
        window.contentViewController = tabs
        window.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private static func item(_ label: String, _ symbol: String, _ vc: NSViewController) -> NSTabViewItem {
        let item = NSTabViewItem(viewController: vc)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
}

/// A pane: a vertical stack of rows with standard margins.
@MainActor
class SettingsPane: NSViewController {
    let stack = NSStackView()

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        build()
        view = stack
        preferredContentSize = NSSize(width: 520, height: max(140, stack.fittingSize.height))
    }

    func build() {}

    /// A bordered text view of fixed size, as tall as `height`.
    func scrollableText(_ scroll: NSScrollView, height: CGFloat) -> NSScrollView {
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.widthAnchor.constraint(equalToConstant: 472).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroll
    }

    func note(_ text: String) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: text)
        f.textColor = .secondaryLabelColor
        f.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        f.preferredMaxLayoutWidth = 460
        return f
    }
}

@MainActor
final class GeneralPane: SettingsPane {
    let openTarget = NSPopUpButton()
    let autoUpdate = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    private let updates: SettingsWindowController.UpdateSetting?

    init(updates: SettingsWindowController.UpdateSetting?) {
        self.updates = updates
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func build() {
        openTarget.addItems(withTitles: ["Current window", "New window"])
        openTarget.selectItem(at: Preferences.openInNewWindow ? 1 : 0)
        openTarget.target = self
        openTarget.action = #selector(openTargetChanged(_:))
        openTarget.setAccessibilityLabel("Open files and folders in")
        let row = NSStackView(views: [NSTextField(labelWithString: "Open files and folders in:"), openTarget])
        stack.addArrangedSubview(row)
        stack.addArrangedSubview(note("Applies to Finder, the Dock and the Open panels. Hold Option to do the opposite."))
        autoUpdate.target = self
        autoUpdate.action = #selector(autoUpdateChanged(_:))
        autoUpdate.state = updates?.get() == true ? .on : .off
        autoUpdate.isEnabled = updates != nil
        stack.addArrangedSubview(autoUpdate)
        if updates == nil { stack.addArrangedSubview(note("Updates are not available in this build.")) }
    }

    @objc func openTargetChanged(_ sender: NSPopUpButton) { Preferences.openInNewWindow = sender.indexOfSelectedItem == 1 }
    @objc func autoUpdateChanged(_ sender: NSButton) { updates?.set(sender.state == .on) }
}

@MainActor
final class EditorPane: SettingsPane {
    let minimap = NSButton(checkboxWithTitle: "Show minimap", target: nil, action: nil)
    let lineNumbers = NSButton(checkboxWithTitle: "Show line numbers", target: nil, action: nil)
    let fontFamily = NSPopUpButton()
    let fontSize = NSPopUpButton()
    static let systemFontTitle = "SF Mono (System)"

    override func build() {
        // First item: the system monospaced font (nil family); then the installed monospaced families.
        fontFamily.addItem(withTitle: Self.systemFontTitle)
        fontFamily.menu?.addItem(.separator())
        fontFamily.addItems(withTitles: Preferences.monospacedFamilies())
        fontFamily.target = self
        fontFamily.action = #selector(fontFamilyChanged(_:))
        fontFamily.setAccessibilityLabel("Editor font")
        fontSize.addItems(withTitles: Preferences.fontSizes.map { "\(Int($0)) pt" })
        fontSize.target = self
        fontSize.action = #selector(fontSizeChanged(_:))
        fontSize.setAccessibilityLabel("Editor font size")
        stack.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Font:"), fontFamily, fontSize]))
        stack.addArrangedSubview(note("Monospaced fonts installed on this Mac. Applies to every window."))
        showFont()
        minimap.target = self
        minimap.action = #selector(minimapChanged(_:))
        minimap.state = Preferences.showMinimap ? .on : .off
        stack.addArrangedSubview(minimap)
        stack.addArrangedSubview(note("An overview strip on the right edge of every editor. Also in View › Show Minimap."))
        lineNumbers.target = self
        lineNumbers.action = #selector(lineNumbersChanged(_:))
        lineNumbers.state = Preferences.showLineNumbers ? .on : .off
        stack.addArrangedSubview(lineNumbers)
        stack.addArrangedSubview(note("A column of line numbers on the left. Also in View › Show Line Numbers."))
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged(_:)),
                                               name: Preferences.didChange, object: nil)
    }

    @objc func minimapChanged(_ sender: NSButton) { Preferences.showMinimap = sender.state == .on }
    @objc func lineNumbersChanged(_ sender: NSButton) { Preferences.showLineNumbers = sender.state == .on }
    @objc func fontFamilyChanged(_ sender: NSPopUpButton) {
        Preferences.editorFontFamily = sender.indexOfSelectedItem == 0 ? nil : sender.titleOfSelectedItem
    }
    @objc func fontSizeChanged(_ sender: NSPopUpButton) {
        Preferences.editorFontSize = Preferences.fontSizes[sender.indexOfSelectedItem]
    }
    @objc func preferencesChanged(_ note: Notification) {
        minimap.state = Preferences.showMinimap ? .on : .off
        lineNumbers.state = Preferences.showLineNumbers ? .on : .off
        showFont()
    }

    private func showFont() {
        if let family = Preferences.editorFontFamily, fontFamily.indexOfItem(withTitle: family) > 0 {
            fontFamily.selectItem(withTitle: family)
        } else {
            fontFamily.selectItem(at: 0)
        }
        fontSize.selectItem(at: Preferences.fontSizes.firstIndex(of: Preferences.editorFontSize) ?? 3)
    }
}

@MainActor
final class FoldersPane: SettingsPane, NSTextViewDelegate {
    private let scroll = NSTextView.scrollableTextView()
    var excludes: NSTextView { scroll.documentView as! NSTextView }

    override func build() {
        stack.addArrangedSubview(NSTextField(labelWithString: "Exclude from folders (gitignore patterns, one per line):"))
        excludes.isRichText = false
        excludes.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        excludes.isAutomaticQuoteSubstitutionEnabled = false
        excludes.isAutomaticDashSubstitutionEnabled = false
        excludes.isAutomaticSpellingCorrectionEnabled = false
        excludes.string = Preferences.folderExcludes.joined(separator: "\n")
        excludes.delegate = self
        excludes.setAccessibilityLabel("Exclude patterns")
        stack.addArrangedSubview(scrollableText(scroll, height: 120))
        stack.addArrangedSubview(note("Example: node_modules/ or *.min.js. Hidden folders and .gitignore entries are "
            + "always left out of the index. Applies to folders opened afterwards."))
    }

    func textDidChange(_ notification: Notification) {
        Preferences.folderExcludes = excludes.string.split(separator: "\n").map(String.init)
    }
}

@MainActor
final class AcknowledgementsPane: SettingsPane {
    static var text: String {
        Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "Acknowledgements are missing from this build."
    }

    private let scroll = NSTextView.scrollableTextView()
    var textView: NSTextView { scroll.documentView as! NSTextView }

    override func build() {
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.string = Self.text
        textView.setAccessibilityLabel("Third-party licenses")
        stack.addArrangedSubview(note("CleanerEdit includes the following open-source software:"))
        stack.addArrangedSubview(scrollableText(scroll, height: 320))
    }
}
