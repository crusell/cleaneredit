import AppKit
import EditorCore
import XCTest
@testable import CleanerEdit

/// Phase 9: document types, privacy manifest, acknowledgements, settings, accessibility.
@MainActor
final class ReleaseTests: XCTestCase {
    var dir: URL!
    var wc: MainWindowController?
    private var savedDefaults: UserDefaults!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("p9-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Document.buffersOverride = dir.appendingPathComponent("buffers")
        savedDefaults = Preferences.defaults
        let suite = "p9-tests-\(UUID().uuidString)"
        Preferences.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        Preferences.defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        if let wc {
            for t in wc.tabs { t.close() }
            wc.window?.orderOut(nil)
        }
        Preferences.defaults = savedDefaults
        Document.buffersOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Bundle (PLAN 4 distribution checklist)

    func testDocumentTypes() throws {
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        func entry(for uti: String) -> [String: Any]? {
            types.first { ($0["LSItemContentTypes"] as? [String])?.contains(uti) == true }
        }
        for uti in ["public.text", "public.plain-text", "public.source-code", "net.daringfireball.markdown", "public.json"] {
            let e = try XCTUnwrap(entry(for: uti), uti)
            XCTAssertEqual(e["CFBundleTypeRole"] as? String, "Editor", uti)
            XCTAssertEqual(e["LSHandlerRank"] as? String, "Default", uti)
        }
        // Any file can be opened, without becoming the default app for unknown types.
        let data = try XCTUnwrap(entry(for: "public.data"))
        XCTAssertEqual(data["LSHandlerRank"] as? String, "Alternate")
        XCTAssertEqual(entry(for: "public.folder")?["LSHandlerRank"] as? String, "Alternate")
        // Ad-hoc builds have no feed, so no updater and no network use.
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CEFeedURL") as? String, "")
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "SUEnableAutomaticChecks"),
                     "absent, so Sparkle asks on the second launch (opt-in)")
        // Freed malloc memory goes back to the system (PLAN 3.12; soak footprint).
        let env = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String]
        XCTAssertEqual(env?["MallocSpaceEfficient"], "1")
    }

    func testPrivacyManifest() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
        XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [Any])?.count, 0)
        let apis = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasons: [String: [String]] = [:]
        for a in apis { reasons[a["NSPrivacyAccessedAPIType"] as? String ?? ""] = a["NSPrivacyAccessedAPITypeReasons"] as? [String] }
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategoryFileTimestamp"], ["3B52.1", "C617.1"])
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(reasons["NSPrivacyAccessedAPICategorySystemBootTime"], ["35F9.1"])
        XCTAssertNil(reasons["NSPrivacyAccessedAPICategoryDiskSpace"], "no statfs or volume capacity queries")
    }

    func testAcknowledgementsListEveryComponent() {
        let text = AcknowledgementsPane.text
        for name in ["PCRE2", "sljit", "tree-sitter\n", "cmark-gfm", "Sparkle\n", "MIT License", "BSD"] {
            XCTAssertTrue(text.contains(name), name)
        }
        // One license per compiled grammar (22 languages; Markdown and TypeScript have two parsers each).
        let grammars = ["bash", "c", "c_sharp", "cpp", "css", "go", "html", "java", "javascript", "json", "kotlin",
                        "markdown", "markdown_inline", "php", "python", "ruby", "rust", "sql", "swift", "toml", "tsx",
                        "typescript", "xml", "yaml"]
        for g in grammars { XCTAssertTrue(text.contains("tree-sitter grammar: \(g)\n"), g) }
    }

    // MARK: Settings

    func testEditorFontSettingAndSharedShaper() {
        XCTAssertNil(Preferences.editorFontFamily)
        XCTAssertEqual(Preferences.editorFontSize, 13)
        XCTAssertTrue(Preferences.editorFont.isFixedPitch)
        let before = LineShaper.shared(scale: 2)
        Preferences.editorFontFamily = "Menlo"
        Preferences.editorFontSize = 99
        XCTAssertEqual(Preferences.editorFontSize, 28, "clamped to the largest size")
        XCTAssertEqual(Preferences.editorFont.familyName, "Menlo")
        let after = LineShaper.shared(scale: 2)
        XCTAssertFalse(before === after, "a font change replaces the shared shaper")
        XCTAssertEqual(CTFontGetSize(after.style.font), 28)
        Preferences.editorFontFamily = "No Such Font"
        XCTAssertTrue(Preferences.editorFont.isFixedPitch, "a missing family falls back to the system font")
        XCTAssertTrue(Preferences.monospacedFamilies().contains("Menlo"))
    }

    func testOpenInNewWindowSettingAndOption() {
        XCTAssertFalse(Preferences.openInNewWindow)
        XCTAssertFalse(Preferences.opensInNewWindow(optionHeld: false))
        XCTAssertTrue(Preferences.opensInNewWindow(optionHeld: true))
        Preferences.openInNewWindow = true
        XCTAssertTrue(Preferences.opensInNewWindow(optionHeld: false))
        XCTAssertFalse(Preferences.opensInNewWindow(optionHeld: true), "Option does the opposite")
    }

    func testSettingsPanesChangePreferencesAndWindowsFollow() throws {
        let wc = try XCTUnwrap(MainWindowController.make())
        self.wc = wc
        XCTAssertFalse(wc.editorView.showMinimap)
        let settings = SettingsWindowController(updates: nil)
        let panes = settings.tabs.tabViewItems.map(\.label)
        XCTAssertEqual(panes, ["General", "Editor", "Folders", "Acknowledgements"])

        let editor = try XCTUnwrap(settings.tabs.tabViewItems[1].viewController as? EditorPane)
        _ = editor.view
        editor.minimap.state = .on
        editor.minimapChanged(editor.minimap)
        XCTAssertTrue(Preferences.showMinimap)
        XCTAssertTrue(wc.editorView.showMinimap, "open windows follow the setting")
        wc.toggleMinimap(nil)                         // View menu: the same setting
        XCTAssertFalse(Preferences.showMinimap)
        XCTAssertEqual(editor.minimap.state, .off, "the pane follows the View menu")

        let general = try XCTUnwrap(settings.tabs.tabViewItems[0].viewController as? GeneralPane)
        _ = general.view
        general.openTarget.selectItem(at: 1)
        general.openTargetChanged(general.openTarget)
        XCTAssertTrue(Preferences.openInNewWindow)
        XCTAssertFalse(general.autoUpdate.isEnabled, "no updater in ad-hoc builds")

        let folders = try XCTUnwrap(settings.tabs.tabViewItems[2].viewController as? FoldersPane)
        _ = folders.view
        folders.excludes.string = "node_modules/\n\n  \n*.min.js"
        folders.textDidChange(Notification(name: NSText.didChangeNotification))
        XCTAssertEqual(Preferences.folderExcludes, ["node_modules/", "*.min.js"])
        XCTAssertEqual(FolderController.excludes, ["node_modules/", "*.min.js"])

        let ack = try XCTUnwrap(settings.tabs.tabViewItems[3].viewController as? AcknowledgementsPane)
        _ = ack.view
        XCTAssertTrue(ack.textView.string.contains("PCRE2"))
        XCTAssertFalse(ack.textView.isEditable)
    }

    // MARK: Accessibility (PLAN 3.6)

    func makeView(_ text: String) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(0)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        view.layoutSubtreeIfNeeded()
        view.renderFrame()
        return view
    }

    func testTextAreaLinesAndSelection() throws {
        let v = try makeView("first\nsé😀cond\nthird")
        XCTAssertEqual(v.accessibilityRole(), .textArea)
        XCTAssertEqual(v.accessibilityValue() as? String, "first\nsé😀cond\nthird")
        XCTAssertEqual(v.accessibilityNumberOfCharacters(), 20)
        XCTAssertEqual(v.accessibilityRange(forLine: 1), NSRange(location: 6, length: 9))
        XCTAssertEqual(v.accessibilityLine(for: 7), 1)
        XCTAssertEqual(v.accessibilityString(for: NSRange(location: 15, length: 5)), "third")
        // The emoji is one composed character of two UTF-16 units.
        XCTAssertEqual(v.accessibilityRange(for: 9), NSRange(location: 8, length: 2))
        XCTAssertEqual(v.accessibilityRange(for: 10), NSRange(location: 10, length: 1))

        v.setAccessibilitySelectedTextRange(NSRange(location: 15, length: 5))
        XCTAssertEqual(v.buffer.selection.range, 18..<23)        // bytes: é 2, 😀 4
        XCTAssertEqual(v.accessibilitySelectedText(), "third")
        XCTAssertEqual(v.accessibilityInsertionPointLineNumber(), 2)
        v.setAccessibilitySelectedText("3rd")
        XCTAssertEqual(v.accessibilityValue() as? String, "first\nsé😀cond\n3rd")
        XCTAssertTrue(v.document.buffer.undo())
        XCTAssertEqual(v.accessibilityValue() as? String, "first\nsé😀cond\nthird")
        v.renderFrame()
        XCTAssertEqual(v.accessibilityVisibleCharacterRange(), NSRange(location: 0, length: 20))
    }

    func testSetValueRewritesOnlyTheChangedSpan() throws {
        let doc = Document()
        // An invalid byte (0xFF) shows as U+FFFD; setting the value back must not rewrite it.
        doc.buffer.replace(0..<0, with: Array("a".utf8) + [0xFF] + Array("b😀c\n".utf8))
        doc.buffer.setCaret(0)
        let v = try XCTUnwrap(EditorView(document: doc))
        let value = try XCTUnwrap(v.accessibilityValue() as? String)
        v.setAccessibilityValue(value.replacingOccurrences(of: "c", with: "XY"))
        XCTAssertEqual(doc.tree.copyBytes(0..<doc.tree.byteCount), Array("a".utf8) + [0xFF] + Array("b😀XY\n".utf8))
        XCTAssertEqual(doc.buffer.selection.head, 9, "caret after the change")
    }

    func testValueIsASlidingWindowInLargeDocuments() throws {
        let lines = (0..<20_000).map { "line \($0)" }.joined(separator: "\n")
        let v = try makeView(lines)
        let n = v.accessibilityNumberOfCharacters()
        XCTAssertLessThanOrEqual(n, 2 * EditorView.inputWindowRadius)
        // Move the caret deep into the document: the window follows and holds the caret's line.
        let target = v.tree.lineStart(15_000)
        v.buffer.setCaret(target)
        v.selectionChanged()
        let line = v.accessibilityInsertionPointLineNumber()
        let r = v.accessibilityRange(forLine: line)
        XCTAssertEqual(v.accessibilityString(for: r), "line 15000\n")
        XCTAssertEqual(v.accessibilitySelectedTextRange().location, r.location)
    }

    func testTabBarExposesPressableTabs() throws {
        let wc = try XCTUnwrap(MainWindowController.make())
        self.wc = wc
        for name in ["a.txt", "b.txt"] {
            let url = dir.appendingPathComponent(name)
            try Data("x\n".utf8).write(to: url)
            wc.add(Tab(url: url), activate: true)
        }
        wc.activeDocument?.buffer.replace(0..<0, with: Array("y".utf8))
        wc.refresh()
        let bar = try XCTUnwrap(find(TabBarView.self, in: wc.window?.contentView))
        XCTAssertEqual(bar.accessibilityRole(), .tabGroup)
        let tabs = try XCTUnwrap(bar.accessibilityTabs() as? [TabElement])
        XCTAssertEqual(tabs.map { $0.accessibilityLabel() }, ["a.txt", "b.txt, edited"])
        XCTAssertEqual(tabs.map { $0.isAccessibilitySelected() }, [false, true])
        XCTAssertTrue(tabs[0].accessibilityPerformPress())
        XCTAssertEqual(wc.activeIndex, 0)
        XCTAssertEqual(tabs[0], TabElement(bar: bar, index: 0), "fresh elements compare equal")
        let close = try XCTUnwrap(tabs[0].accessibilityCustomActions()?.first)
        XCTAssertEqual(close.name, "Close Tab")
        XCTAssertTrue(close.handler?() ?? false)
        XCTAssertEqual(wc.tabs.map(\.title), ["b.txt"])
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let v = view as? T { return v }
        for s in view.subviews { if let f = find(type, in: s) { return f } }
        return nil
    }
}
