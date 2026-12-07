import AppKit
import EditorCore

/// Menus built in code (no nib). Window and editor commands go through the responder chain (target nil).
@MainActor
enum MainMenu {
    static func build(target: AppDelegate) -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About CleanerEdit", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if target.canCheckForUpdates {
            let item = appMenu.addItem(withTitle: "Check for Updates…", action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
            item.target = target
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",").target = target
        appMenu.addItem(.separator())
        let services = NSMenu()
        appMenu.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = services
        NSApp.servicesMenu = services
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide CleanerEdit", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit CleanerEdit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(appMenu, title: "CleanerEdit", to: main)

        let file = NSMenu(title: "File")
        file.addItem(withTitle: "New Tab", action: #selector(AppDelegate.newDocument(_:)), keyEquivalent: "n").target = target
        let newTab = file.addItem(withTitle: "New Tab", action: #selector(AppDelegate.newDocument(_:)), keyEquivalent: "t")
        newTab.target = target
        newTab.isHidden = true                  // Cmd-T works, one visible item
        newTab.allowsKeyEquivalentWhenHidden = true
        file.addItem(withTitle: "New Window", action: #selector(AppDelegate.newWindow(_:)), keyEquivalent: "N").target = target
        file.addItem(withTitle: "Open…", action: #selector(AppDelegate.openDocument(_:)), keyEquivalent: "o").target = target
        let openNew = file.addItem(withTitle: "Open in New Window…", action: #selector(AppDelegate.openDocumentInNewWindow(_:)),
                                   keyEquivalent: "o")
        openNew.keyEquivalentModifierMask = [.command, .option]
        openNew.target = target
        file.addItem(withTitle: "Open Folder…", action: #selector(AppDelegate.openFolderPanel(_:)), keyEquivalent: "O").target = target
        // AppKit fills the menu that contains clearRecentDocuments: with the recent documents.
        let recent = NSMenu(title: "Open Recent")
        recent.addItem(withTitle: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: "")
        file.addItem(withTitle: "Open Recent", action: nil, keyEquivalent: "").submenu = recent
        file.addItem(.separator())
        file.addItem(withTitle: "New File in Folder…", action: #selector(MainWindowController.newFileInFolder(_:)),
                     keyEquivalent: "n").keyEquivalentModifierMask = [.command, .option]
        file.addItem(withTitle: "Reveal in Finder", action: #selector(MainWindowController.revealInFinder(_:)), keyEquivalent: "")
        file.addItem(withTitle: "Close Folder", action: #selector(MainWindowController.closeFolder(_:)), keyEquivalent: "")
        file.addItem(.separator())
        file.addItem(withTitle: "Close Tab", action: #selector(MainWindowController.closeTab(_:)), keyEquivalent: "w")
        let closeWindow = file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "W")
        closeWindow.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(withTitle: "Save", action: #selector(MainWindowController.saveDocument(_:)), keyEquivalent: "s")
        file.addItem(withTitle: "Save As…", action: #selector(MainWindowController.saveDocumentAs(_:)), keyEquivalent: "S")
        file.addItem(withTitle: "Recover Unsaved Buffers…", action: #selector(AppDelegate.recoverUnsavedBuffers(_:)),
                     keyEquivalent: "").target = target
        file.addItem(.separator())
        let encodings = NSMenu(title: "Reopen with Encoding")
        for (i, e) in TextEncoding.allCases.enumerated() {
            encodings.addItem(withTitle: e.displayName, action: #selector(MainWindowController.reopenWithEncoding(_:)), keyEquivalent: "").tag = i
        }
        file.addItem(withTitle: "Reopen with Encoding", action: nil, keyEquivalent: "").submenu = encodings
        add(file, title: "File", to: main)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: #selector(EditorView.undo(_:)), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: #selector(EditorView.redo(_:)), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(EditorView.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(EditorView.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(EditorView.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = NSMenu(title: "Find")
        find.addItem(withTitle: "Find…", action: #selector(MainWindowController.showFindBar(_:)), keyEquivalent: "f")
        find.addItem(withTitle: "Find Next", action: #selector(MainWindowController.findNext(_:)), keyEquivalent: "g")
        find.addItem(withTitle: "Find Previous", action: #selector(MainWindowController.findPrevious(_:)), keyEquivalent: "G")
        find.addItem(withTitle: "Use Selection for Find", action: #selector(MainWindowController.useSelectionForFind(_:)), keyEquivalent: "e")
        find.addItem(.separator())
        find.addItem(withTitle: "Find and Replace…", action: #selector(MainWindowController.showFindAndReplace(_:)),
                     keyEquivalent: "f").keyEquivalentModifierMask = [.command, .option]
        find.addItem(withTitle: "Replace", action: #selector(MainWindowController.replace(_:)), keyEquivalent: "")
        find.addItem(withTitle: "Replace All", action: #selector(MainWindowController.replaceAll(_:)), keyEquivalent: "")
        find.addItem(withTitle: "Select All Matches", action: #selector(MainWindowController.selectAllMatches(_:)), keyEquivalent: "")
        find.addItem(.separator())
        find.addItem(withTitle: "Find in Files…", action: #selector(MainWindowController.showFindInFiles(_:)), keyEquivalent: "F")
        edit.addItem(withTitle: "Find", action: nil, keyEquivalent: "").submenu = find
        add(edit, title: "Edit", to: main)

        // Multiple cursors (PLAN 8 Phase 4), Sublime's shortcuts.
        let selection = NSMenu(title: "Selection")
        selection.addItem(withTitle: "Split into Lines", action: #selector(EditorView.splitSelectionIntoLines(_:)), keyEquivalent: "L")
        let above = selection.addItem(withTitle: "Add Cursor Above", action: #selector(EditorView.addCursorAbove(_:)),
                                      keyEquivalent: String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)))
        above.keyEquivalentModifierMask = [.control, .shift]
        let below = selection.addItem(withTitle: "Add Cursor Below", action: #selector(EditorView.addCursorBelow(_:)),
                                      keyEquivalent: String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)))
        below.keyEquivalentModifierMask = [.control, .shift]
        selection.addItem(withTitle: "Add Next Occurrence", action: #selector(EditorView.addNextOccurrence(_:)), keyEquivalent: "d")
        selection.addItem(withTitle: "Select All Occurrences", action: #selector(EditorView.selectAllOccurrences(_:)),
                          keyEquivalent: "g").keyEquivalentModifierMask = [.command, .control]
        selection.addItem(withTitle: "Single Selection", action: #selector(EditorView.singleSelection(_:)), keyEquivalent: "")
        add(selection, title: "Selection", to: main)

        // Markdown editing aids (PLAN 6); enabled in Markdown documents.
        let format = NSMenu(title: "Format")
        format.addItem(withTitle: "Bold", action: #selector(EditorView.toggleBold(_:)), keyEquivalent: "b")
        format.addItem(withTitle: "Italic", action: #selector(EditorView.toggleItalic(_:)), keyEquivalent: "i")
        format.addItem(withTitle: "Inline Code", action: #selector(EditorView.toggleInlineCode(_:)), keyEquivalent: "C")
        format.addItem(withTitle: "Link", action: #selector(EditorView.toggleLink(_:)), keyEquivalent: "k")
        format.addItem(.separator())
        format.addItem(withTitle: "Increase Heading Level", action: #selector(EditorView.increaseHeadingLevel(_:)),
                       keyEquivalent: "=").keyEquivalentModifierMask = [.command, .control]
        format.addItem(withTitle: "Decrease Heading Level", action: #selector(EditorView.decreaseHeadingLevel(_:)),
                       keyEquivalent: "-").keyEquivalentModifierMask = [.command, .control]
        format.addItem(withTitle: "Toggle Checkbox", action: #selector(EditorView.toggleCheckbox(_:)), keyEquivalent: "X")
        add(format, title: "Format", to: main)

        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Show Sidebar", action: #selector(MainWindowController.toggleSidebar(_:)),
                     keyEquivalent: "s").keyEquivalentModifierMask = [.command, .control]
        view.addItem(withTitle: "Show Minimap", action: #selector(MainWindowController.toggleMinimap(_:)), keyEquivalent: "")
        view.addItem(withTitle: "Show Line Numbers", action: #selector(MainWindowController.toggleLineNumbers(_:)),
                     keyEquivalent: "")
        view.addItem(withTitle: "Word Wrap", action: #selector(MainWindowController.toggleWordWrap(_:)), keyEquivalent: "")
        view.addItem(withTitle: "Show Markdown Preview", action: #selector(MainWindowController.toggleMarkdownPreview(_:)),
                     keyEquivalent: "p").keyEquivalentModifierMask = [.command, .option]
        // Syntax (PLAN 3.7): Automatic follows detection; tags are -2 Automatic, -1 Plain Text, else the language.
        let syntax = NSMenu(title: "Syntax")
        syntax.addItem(withTitle: "Automatic", action: #selector(MainWindowController.setSyntax(_:)), keyEquivalent: "").tag = -2
        syntax.addItem(withTitle: "Plain Text", action: #selector(MainWindowController.setSyntax(_:)), keyEquivalent: "").tag = -1
        syntax.addItem(.separator())
        for (i, l) in SyntaxLanguage.allCases.enumerated() {
            syntax.addItem(withTitle: l.displayName, action: #selector(MainWindowController.setSyntax(_:)), keyEquivalent: "").tag = i
        }
        view.addItem(withTitle: "Syntax", action: nil, keyEquivalent: "").submenu = syntax
        view.addItem(.separator())
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
                     keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        add(view, title: "View", to: main)

        let go = NSMenu(title: "Go")
        go.addItem(withTitle: "Command Palette…", action: #selector(MainWindowController.showCommandPalette(_:)), keyEquivalent: "P")
        go.addItem(withTitle: "Go to File…", action: #selector(MainWindowController.goToFile(_:)), keyEquivalent: "p")
        go.addItem(withTitle: "Go to Line…", action: #selector(MainWindowController.goToLine(_:)), keyEquivalent: "l")
        go.addItem(withTitle: "Go to Heading…", action: #selector(MainWindowController.goToHeading(_:)), keyEquivalent: "")
        add(go, title: "Go", to: main)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Show Next Tab", action: #selector(MainWindowController.selectNextTab(_:)), keyEquivalent: "}")
        window.addItem(withTitle: "Show Previous Tab", action: #selector(MainWindowController.selectPreviousTab(_:)), keyEquivalent: "{")
        window.addItem(withTitle: "Move Tab to New Window", action: #selector(MainWindowController.moveTabToNewWindow(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        // AppKit lists the windows below (windowsMenu); ⌘` cycles through them.
        add(window, title: "Window", to: main)
        NSApp.windowsMenu = window
        return main
    }

    private static func add(_ menu: NSMenu, title: String, to main: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }
}
