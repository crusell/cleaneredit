import AppKit
import EditorCore
import Synchronization

/// Command palette (PLAN 3.10): a field over a list. Plain text fuzzy-filters the menu commands and open tabs,
/// `:123` (or `:123:4`) goes to a line, `#` lists Markdown headings. Commands come from the main menu, so the
/// table is the menu itself and stays in step with it.
///
/// Quick-open (PLAN 3.11) is the same palette in files mode (⌘P): plain text matches the open tabs and the files
/// of the window's folder (ranked off the main thread over the folder index); `>` switches to commands.
@MainActor
final class CommandPalette: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct Item {
        enum Action {
            case menu(NSMenuItem)
            case tab(Int)
            /// A file of the folder, relative path.
            case file(String)
            case line(Int, column: Int?)
            case offset(Int)
            case none
        }
        let title: String
        let detail: String
        /// Matched characters (unicode scalar offsets into `title`), shown in bold.
        let matched: [Int]
        let action: Action
    }

    static let rowHeight: CGFloat = 26
    static let maxRows = 12

    let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let background = NSVisualEffectView()
    private(set) var items: [Item] = []
    weak var controller: MainWindowController?
    private var headings: [MarkdownHeading]?

    enum Mode { case commands, files }
    private(set) var mode: Mode = .commands
    /// Ranked file items of the last finished folder search, and the query they are for.
    private var fileResults: (query: String, items: [Item])?
    /// The folder index changed since `fileResults` was ranked (it still shows until the new ranking).
    private var fileResultsStale = false
    private var fileSearch: Task<Void, Never>?
    private var fileGeneration = 0
    /// Folders up to this many files are ranked on the main thread (no flicker); larger ones in the background.
    static let syncFileLimit = 5000
    /// Tests: called when a background file ranking has been applied.
    var onFilesRanked: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        background.material = .popover
        background.blendingMode = .withinWindow
        background.state = .active
        addSubview(background)
        field.placeholderString = "Command, tab, :line or #heading"
        field.font = .systemFont(ofSize: 15)
        field.focusRingType = .none
        field.bezelStyle = .roundedBezel
        field.delegate = self
        addSubview(field)
        let column = NSTableColumn(identifier: .init("item"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(rowClicked(_:))
        table.action = #selector(rowClicked(_:))
        table.setAccessibilityLabel("Commands")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Height for the current number of items.
    var preferredHeight: CGFloat { 44 + CGFloat(min(Self.maxRows, max(1, items.count))) * Self.rowHeight + 8 }

    override func layout() {
        super.layout()
        background.frame = bounds
        field.frame = NSRect(x: 10, y: bounds.height - 38, width: bounds.width - 20, height: 28)
        scroll.frame = NSRect(x: 4, y: 4, width: bounds.width - 8, height: bounds.height - 48)
        table.tableColumns.first?.width = scroll.contentSize.width
    }

    func open(with text: String, mode: Mode = .commands) {
        self.mode = mode
        fileResults = nil
        fileResultsStale = false
        field.placeholderString = mode == .files ? "File, :line, #heading or >command" : "Command, tab, :line or #heading"
        headings = nil
        field.stringValue = text
        update()
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    // MARK: Items

    func update() {
        let q = field.stringValue
        if q.hasPrefix(":") {
            items = [lineItem(String(q.dropFirst()))]
        } else if q.hasPrefix("#") {
            items = headingItems(String(q.dropFirst()))
        } else if mode == .files && !q.hasPrefix(">") {
            items = fileItems(q)
        } else {
            items = commandItems(mode == .files ? String(q.dropFirst()) : q)
        }
        table.reloadData()
        if !items.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        controller?.layoutPalette()
    }

    private func lineItem(_ s: String) -> Item {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard let line = parts.first ?? nil, line > 0 else {
            return Item(title: "Type a line number", detail: "", matched: [], action: .none)
        }
        let column = parts.count > 1 ? parts[1] : nil
        let doc = controller?.activeDocument
        guard let tree = doc?.tree, tree.newlinesKnown else {
            return Item(title: "Line numbers are not ready yet", detail: "", matched: [], action: .none)
        }
        let total = tree.newlineCount + 1
        let target = min(line, total)
        return Item(title: "Go to line \(target)" + (column.map { ", column \($0)" } ?? ""),
                    detail: "\(total) lines", matched: [], action: .line(target, column: column))
    }

    private func headingItems(_ q: String) -> [Item] {
        if headings == nil { headings = controller?.activeDocument?.tree.markdownHeadings() ?? [] }
        let hs = headings ?? []
        let ranked = FuzzyMatch.rank(q.trimmingCharacters(in: .whitespaces), hs) { String(repeating: "  ", count: $0.level - 1) + $0.title }
        if ranked.isEmpty { return [Item(title: hs.isEmpty ? "No headings" : "No matching heading", detail: "", matched: [], action: .none)] }
        return ranked.map { h, r in
            Item(title: String(repeating: "  ", count: h.level - 1) + h.title, detail: "H\(h.level)", matched: r.positions,
                 action: .offset(h.offset))
        }
    }

    private func tabItems(_ q: String) -> [Item] {
        guard let controller else { return [] }
        let tabs = controller.tabs.enumerated().filter { $0.element.findResults == nil }
        return FuzzyMatch.rank(q, Array(tabs), key: { $0.element.title }).map { t, r in
            Item(title: t.element.title, detail: "open · " + (t.element.url?.deletingLastPathComponent().path ?? ""),
                 matched: r.positions, action: .tab(t.offset))
        }
    }

    /// Open tabs first, then the folder's files (ranked by `FuzzyPath`).
    private func fileItems(_ q: String) -> [Item] {
        let tabs = tabItems(q)
        guard let folder = controller?.folder else {
            return tabs.isEmpty ? [Item(title: "No matching tab (open a folder to search files)", detail: "", matched: [], action: .none)] : tabs
        }
        let openPaths = Set(controller?.tabs.compactMap { $0.url.flatMap(folder.relativePath) } ?? [])
        let list = folder.index.snapshot
        if list.count <= Self.syncFileLimit {
            return tabs + Self.rankFiles(q, list, excluding: openPaths).map(\.item)
        }
        if let r = fileResults, r.query == q, !fileResultsStale { return tabs + r.items }
        fileSearch?.cancel()
        fileGeneration += 1
        let gen = fileGeneration
        let worker = Task.detached(priority: .userInitiated) {
            // FuzzyPath polls `isCancelled` on its worker threads, where `Task.isCancelled` is always false.
            let flag = CancelFlag()
            return await withTaskCancellationHandler {
                Self.rankFiles(q, list, excluding: openPaths, isCancelled: { flag.value.load(ordering: .relaxed) })
            } onCancel: { flag.value.store(true, ordering: .relaxed) }
        }
        fileSearch = Task { [weak self] in
            let found = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, self.fileGeneration == gen else { return }
            self.fileResults = (q, found.map(\.item))
            self.fileResultsStale = false
            if self.field.stringValue == q { self.update() }
            self.onFilesRanked?()
        }
        // Meanwhile: the tabs, and the previous ranking (it narrows as you type).
        return tabs + (fileResults?.items ?? [])
    }

    /// The folder index changed: rank the files again.
    func indexChanged() {
        fileResultsStale = true
        update()
    }

    final class CancelFlag: Sendable {
        let value = Atomic<Bool>(false)
    }

    struct FileHit: Sendable {
        let name: String
        let dir: String
        let matched: [Int]
        let path: String
        @MainActor var item: Item { Item(title: name, detail: dir, matched: matched, action: .file(path)) }
    }

    /// The 50 best files for `q`, skipping `open` ones (listed as tabs). Bold positions are those in the name.
    nonisolated static func rankFiles(_ q: String, _ list: PathList, excluding open: Set<String>,
                                      isCancelled: () -> Bool = { false }) -> [FileHit] {
        var out: [FileHit] = []
        for hit in FuzzyPath.search(q, in: list, limit: 50 + open.count, isCancelled: isCancelled) {
            let bytes = list.bytes(hit.index)
            let ns = list.nameStart(hit.index)
            let rel = String(decoding: bytes, as: UTF8.self)
            if open.contains(rel) { continue }
            let inName = hit.positions.filter { $0 >= ns }.map { $0 - ns }
            out.append(FileHit(name: String(decoding: bytes[ns...], as: UTF8.self),
                               dir: ns > 0 ? String(decoding: bytes[..<(ns - 1)], as: UTF8.self) : "",
                               matched: scalarOffsets(inName, in: bytes[ns...]), path: rel))
            if out.count == 50 { break }
        }
        return out
    }

    private func commandItems(_ q: String) -> [Item] {
        var all: [Item] = []
        if let controller {
            for (i, tab) in controller.tabs.enumerated() {
                all.append(Item(title: "Tab: " + tab.title, detail: tab.url?.deletingLastPathComponent().path ?? "",
                                matched: [], action: .tab(i)))
            }
        }
        if let menu = NSApp.mainMenu { collect(menu, path: "", into: &all) }
        let ranked = FuzzyMatch.rank(q, all, key: \.title)
        return ranked.map { item, r in Item(title: item.title, detail: item.detail, matched: r.positions, action: item.action) }
    }

    /// Menu commands with an action, skipping hidden items, the Services menu and AppKit's recent documents.
    private func collect(_ menu: NSMenu, path: String, into out: inout [Item]) {
        for item in menu.items where !item.isSeparatorItem && !item.isHidden {
            if let sub = item.submenu {
                if sub === NSApp.servicesMenu || item.title == "Open Recent" { continue }
                let prefix = menu === NSApp.mainMenu || item.title.isEmpty ? "" : path + item.title + " › "
                collect(sub, path: menu === NSApp.mainMenu ? "" : prefix, into: &out)
                continue
            }
            guard let action = item.action, action != #selector(MainWindowController.showCommandPalette(_:)),
                  action != #selector(MainWindowController.goToLine(_:)) else { continue }
            out.append(Item(title: path + item.title, detail: Self.shortcut(item), matched: [], action: .menu(item)))
        }
    }

    static func shortcut(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        var s = ""
        let m = item.keyEquivalentModifierMask
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        let key = item.keyEquivalent
        if m.contains(.shift) || key != key.lowercased() { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        switch key {
        case "\u{1B}": return s + "⎋"
        case String(Character(UnicodeScalar(NSUpArrowFunctionKey)!)): return s + "↑"
        case String(Character(UnicodeScalar(NSDownArrowFunctionKey)!)): return s + "↓"
        default: return s + key.uppercased()
        }
    }

    // MARK: Running

    func runSelected() {
        let row = table.selectedRow
        guard items.indices.contains(row) else { return }
        controller?.runPaletteItem(items[row])
    }

    @objc private func rowClicked(_ sender: Any?) {
        if table.clickedRow >= 0 { table.selectRowIndexes([table.clickedRow], byExtendingSelection: false); runSelected() }
    }

    func controlTextDidChange(_ obj: Notification) { update() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.insertNewline(_:)): runSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): controller?.closePalette(); return true
        default: return false
        }
    }

    private func move(_ d: Int) {
        guard !items.isEmpty else { return }
        let row = min(items.count - 1, max(0, table.selectedRow + d))
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? PaletteCell ?? PaletteCell()
        cell.identifier = id
        cell.show(items[row])
        return cell
    }
}

/// One palette row: title with matched characters in bold, shortcut or detail on the right.
@MainActor
final class PaletteCell: NSTableCellView {
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingMiddle
        detail.textColor = .secondaryLabelColor
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingHead
        detail.font = .systemFont(ofSize: 12)
        addSubview(title)
        addSubview(detail)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h: CGFloat = 18, y = (bounds.height - h) / 2
        let dw = min(220, bounds.width * 0.35)
        detail.frame = NSRect(x: bounds.width - dw - 10, y: y, width: dw, height: h)
        title.frame = NSRect(x: 10, y: y, width: bounds.width - dw - 26, height: h)
    }

    func show(_ item: CommandPalette.Item) {
        let font = NSFont.systemFont(ofSize: 13)
        let s = NSMutableAttributedString(string: item.title, attributes: [.font: font])
        let scalars = Array(item.title.unicodeScalars)
        var utf16Offsets: [Int] = []
        var u = 0
        for sc in scalars { utf16Offsets.append(u); u += sc.utf16.count }
        for p in item.matched where p < scalars.count {
            s.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13),
                           range: NSRange(location: utf16Offsets[p], length: scalars[p].utf16.count))
        }
        title.attributedStringValue = s
        detail.stringValue = item.detail
        setAccessibilityLabel(item.title + (item.detail.isEmpty ? "" : ", " + item.detail))
    }
}
