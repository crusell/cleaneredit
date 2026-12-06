import AppKit
import EditorCore

/// The folder sidebar (PLAN 3.11): a lazily expanded `NSOutlineView`. A directory is listed (off the main thread)
/// the first time it is shown expanded, and relisted when FSEvents reports a change in it; nodes are kept by name,
/// so expansion survives a refresh. New file, rename, move to Trash and reveal in Finder are in the context menu.
@MainActor
final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    final class Node {
        let name: String
        let isDirectory: Bool
        weak var parent: Node?
        /// Nil until listed.
        var children: [Node]?
        var loading = false
        /// A change was reported while a listing was in flight: list again when it lands.
        var reloadPending = false

        init(name: String, isDirectory: Bool, parent: Node?) {
            self.name = name
            self.isDirectory = isDirectory
            self.parent = parent
        }

        /// Path relative to the folder root ("" for the root).
        var path: String {
            guard let parent else { return "" }
            let p = parent.path
            return p.isEmpty ? name : p + "/" + name
        }
    }

    static let defaultWidth: CGFloat = 230
    let outline = NSOutlineView()
    private let scroll = NSScrollView()
    private let background = NSVisualEffectView()
    private(set) var root: Node?
    weak var folder: FolderController?

    var onOpen: ((URL) -> Void)?
    var onNewFile: ((String) -> Void)?
    var onRename: ((String) -> Void)?
    var onTrash: (([String]) -> Void)?
    var onReveal: (([String]) -> Void)?
    /// The root listing is shown (measurements: "tree shown").
    var onRootShown: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        background.material = .sidebar
        background.blendingMode = .behindWindow
        background.state = .followsWindowActiveState
        addSubview(background)
        let column = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.backgroundColor = .clear
        outline.allowsMultipleSelection = true
        outline.autosaveExpandedItems = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked(_:))
        outline.setAccessibilityLabel("Folder")
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        background.frame = bounds
        scroll.frame = bounds
        outline.tableColumns.first?.width = scroll.contentSize.width
    }

    /// Shows `folder`, listing its top level.
    func show(_ folder: FolderController?) {
        self.folder = folder
        root = folder.map { _ in Node(name: "", isDirectory: true, parent: nil) }
        outline.reloadData()
        if let root { load(root) }
    }

    // MARK: Loading

    private func load(_ node: Node) {
        guard let folder else { return }
        if node.loading {
            if node.children != nil { node.reloadPending = true }      // a refresh, not the first listing
            return
        }
        node.loading = true
        let path = node.path
        folder.list(path) { [weak self, weak node] entries in
            guard let self, let node, self.folder === folder else { return }
            node.loading = false
            self.apply(entries ?? [], to: node)
            if node === self.root { self.onRootShown?() }
            if node.reloadPending {
                node.reloadPending = false
                self.load(node)
            }
        }
    }

    /// New listing for `node`: existing children with the same name and kind are kept (their listings and
    /// expansion survive).
    private func apply(_ entries: [FolderController.Entry], to node: Node) {
        let old = Dictionary((node.children ?? []).map { ("\($0.isDirectory)/\($0.name)", $0) }, uniquingKeysWith: { a, _ in a })
        let expanded = (node.children ?? []).filter { outline.isItemExpanded($0) }
        node.children = entries.map { e in old["\(e.isDirectory)/\(e.name)"] ?? Node(name: e.name, isDirectory: e.isDirectory, parent: node) }
        if node === root { outline.reloadData() } else { outline.reloadItem(node, reloadChildren: true) }
        for n in expanded where n.parent === node && node.children!.contains(where: { $0 === n }) { outline.expandItem(n) }
    }

    /// FSEvents reported changes in these directories (nil: anywhere). Loaded ones are listed again.
    func refresh(_ dirs: [String]?) {
        guard let root else { return }
        guard let dirs else {
            var stack = [root]
            while let n = stack.popLast() {
                guard let c = n.children else { continue }
                load(n)
                stack.append(contentsOf: c)
            }
            return
        }
        for d in Set(dirs) { if let n = node(at: d), n.children != nil { load(n) } }
    }

    /// The loaded node at `path`, if any.
    func node(at path: String) -> Node? {
        guard var n = root else { return nil }
        if path.isEmpty { return n }
        for comp in path.split(separator: "/") {
            guard let next = n.children?.first(where: { $0.name == comp }) else { return nil }
            n = next
        }
        return n
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = (item as? Node) ?? root else { return 0 }
        if node.children == nil { load(node); return 0 }
        return node.children!.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node) ?? root)!.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.isDirectory ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("file")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeCell(id)
        cell.textField?.stringValue = node.name
        cell.imageView?.image = NSImage(systemSymbolName: node.isDirectory ? "folder" : "doc", accessibilityDescription: nil)
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let image = NSImageView()
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingMiddle
        for v in [image, text] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(v)
        }
        cell.imageView = image
        cell.textField = text
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 16),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    // MARK: Actions

    @objc private func clicked(_ sender: Any?) {
        let row = outline.clickedRow
        guard row >= 0, let node = outline.item(atRow: row) as? Node, !node.isDirectory, let folder else { return }
        onOpen?(folder.absoluteURL(node.path))
    }

    /// Return opens the selected files.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            openSelected(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    /// The clicked row's nodes (the selection, if the click was inside it), else the selection.
    private func selectedNodes() -> [Node] {
        let clicked = outline.clickedRow
        var rows = outline.selectedRowIndexes
        if clicked >= 0, !rows.contains(clicked) { rows = [clicked] }
        return rows.compactMap { outline.item(atRow: $0) as? Node }
    }

    /// Where a new file goes: the clicked directory, the clicked file's directory, or the root.
    var targetDirectory: String {
        guard let n = selectedNodes().first else { return "" }
        return n.isDirectory ? n.path : (n.parent?.path ?? "")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let nodes = selectedNodes()
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        if nodes.contains(where: { !$0.isDirectory }) { add("Open", #selector(openSelected(_:))) }
        add("New File…", #selector(newFile(_:)))
        if nodes.count == 1 { add("Rename…", #selector(rename(_:))) }
        if !nodes.isEmpty {
            menu.addItem(.separator())
            add("Move to Trash", #selector(trash(_:)))
            add("Reveal in Finder", #selector(reveal(_:)))
        }
    }

    @objc private func openSelected(_ sender: Any?) {
        guard let folder else { return }
        for n in selectedNodes() where !n.isDirectory { onOpen?(folder.absoluteURL(n.path)) }
    }

    @objc private func newFile(_ sender: Any?) { onNewFile?(targetDirectory) }
    @objc private func rename(_ sender: Any?) { if let n = selectedNodes().first { onRename?(n.path) } }
    @objc private func trash(_ sender: Any?) { onTrash?(selectedPaths) }
    @objc private func reveal(_ sender: Any?) { onReveal?(selectedPaths) }

    /// Selected paths, for the menu commands.
    var selectedPaths: [String] { selectedNodes().map(\.path) }
}
