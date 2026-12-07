import AppKit

/// User settings (PLAN 9 Settings), stored in UserDefaults. Changes apply to every window at once.
@MainActor
enum Preferences {
    static let showMinimapKey = "ShowMinimap"
    static let showLineNumbersKey = "ShowLineNumbers"
    static let openInNewWindowKey = "OpenInNewWindow"
    /// Folder exclude list, gitignore syntax (PLAN 3.11); used by folders opened afterwards.
    static let folderExcludesKey = "FolderExcludePatterns"
    static let editorFontFamilyKey = "EditorFontFamily"
    static let editorFontSizeKey = "EditorFontSize"
    static let defaultFontSize: CGFloat = 13
    static let fontSizes: [CGFloat] = [10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24, 28]

    /// Posted on the main thread after any setting here changes.
    static let didChange = Notification.Name("CleanerEditPreferencesDidChange")

    static var defaults = UserDefaults.standard

    /// Minimap on the right edge of every editor (PLAN 3.4), default off.
    static var showMinimap: Bool {
        get { defaults.bool(forKey: showMinimapKey) }
        set { set(newValue, showMinimapKey) }
    }

    /// Line numbers in a gutter on the left of every editor, default off.
    static var showLineNumbers: Bool {
        get { defaults.bool(forKey: showLineNumbersKey) }
        set { set(newValue, showLineNumbersKey) }
    }

    /// Files and folders opened from Finder, the Dock or the Open panels go to a new window instead of the
    /// current one (PLAN 3.13). Default off.
    static var openInNewWindow: Bool {
        get { defaults.bool(forKey: openInNewWindowKey) }
        set { set(newValue, openInNewWindowKey) }
    }

    static var folderExcludes: [String] {
        get { defaults.stringArray(forKey: folderExcludesKey) ?? [] }
        set { set(newValue.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }, folderExcludesKey) }
    }

    /// Editor font family; nil is the system monospaced font (SF Mono), the default.
    static var editorFontFamily: String? {
        get { defaults.string(forKey: editorFontFamilyKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { set(newValue ?? "", editorFontFamilyKey) }
    }

    static var editorFontSize: CGFloat {
        get {
            let v = defaults.double(forKey: editorFontSizeKey)
            return v == 0 ? defaultFontSize : min(max(CGFloat(v), fontSizes.first!), fontSizes.last!)
        }
        set { set(Double(newValue), editorFontSizeKey) }
    }

    /// The editor font from the settings; the system monospaced font when the chosen family is gone.
    static var editorFont: NSFont {
        let size = editorFontSize
        if let family = editorFontFamily,
           let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) { return font }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Installed fixed-pitch font families, for the font menu in Settings.
    static func monospacedFamilies() -> [String] {
        let fm = NSFontManager.shared
        return fm.availableFontFamilies.filter {
            !$0.hasPrefix(".") && fm.font(withFamily: $0, traits: [], weight: 5, size: 13)?.isFixedPitch == true
        }
    }

    /// Whether an open goes to a new window: Option held does the opposite of the setting.
    static func opensInNewWindow(optionHeld: Bool) -> Bool { openInNewWindow != optionHeld }

    /// `opensInNewWindow` with the Option key as it is now.
    static var opensInNewWindowNow: Bool { opensInNewWindow(optionHeld: NSEvent.modifierFlags.contains(.option)) }

    private static func set(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
