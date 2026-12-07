import AppKit

/// User settings (PLAN 9 Settings), stored in UserDefaults. Changes apply to every window at once.
@MainActor
enum Preferences {
    static let showMinimapKey = "ShowMinimap"
    static let openInNewWindowKey = "OpenInNewWindow"
    /// Folder exclude list, gitignore syntax (PLAN 3.11); used by folders opened afterwards.
    static let folderExcludesKey = "FolderExcludePatterns"

    /// Posted on the main thread after any setting here changes.
    static let didChange = Notification.Name("CleanerEditPreferencesDidChange")

    static var defaults = UserDefaults.standard

    /// Minimap on the right edge of every editor (PLAN 3.4), default off.
    static var showMinimap: Bool {
        get { defaults.bool(forKey: showMinimapKey) }
        set { set(newValue, showMinimapKey) }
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

    /// Whether an open goes to a new window: Option held does the opposite of the setting.
    static func opensInNewWindow(optionHeld: Bool) -> Bool { openInNewWindow != optionHeld }

    /// `opensInNewWindow` with the Option key as it is now.
    static var opensInNewWindowNow: Bool { opensInNewWindow(optionHeld: NSEvent.modifierFlags.contains(.option)) }

    private static func set(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
