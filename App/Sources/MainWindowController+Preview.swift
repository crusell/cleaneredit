import AppKit
import EditorCore

/// Markdown preview pane (PLAN 6): opened from View, follows the active tab, scroll-synced both ways.
extension MainWindowController {
    @objc func toggleMarkdownPreview(_ sender: Any?) {
        if preview != nil { return closePreview() }
        let p = MarkdownPreview()
        p.onScroll = { [weak self] line in self?.previewScrolled(toLine: line) }
        window?.contentView?.addSubview(p)
        preview = p
        window?.contentView?.needsLayout = true
        updatePreview()
        editorViewportChanged()
    }

    /// Tears the preview down (its web view and WebKit content process go with it).
    func closePreview() {
        guard let p = preview else { return }
        p.tearDown()
        p.removeFromSuperview()
        preview = nil
        window?.contentView?.needsLayout = true
    }

    /// Shows the active document (or nothing for a results tab) with images from the open folder.
    func updatePreview() {
        guard let p = preview else { return }
        p.show(activeTab?.findResults == nil ? activeDocument : nil, folder: folder?.root)
        editorViewportChanged()
    }

    /// The editor's top line, 1-based and fractional (nil until line numbers are known).
    var editorTopLine: Double? {
        let tree = editorView.tree
        guard tree.newlinesKnown else { return nil }
        let s = editorView.viewState
        return Double(tree.newlines(before: min(s.anchor, tree.byteCount)) + 1) + Double(s.yOffset / editorView.style.rowHeight)
    }

    func editorViewportChanged() {
        guard let p = preview, !followingPreview, let line = editorTopLine else { return }
        p.editorScrolled(toLine: line)
    }

    /// The user scrolled the preview: put that source line at the top of the editor.
    func previewScrolled(toLine line: Double) {
        let tree = editorView.tree
        guard tree.newlinesKnown, activeDocument === preview?.document else { return }
        let l = max(0, min(Int(line) - 1, tree.newlineCount))
        followingPreview = true
        defer { followingPreview = false }
        editorView.scrollTo(offset: tree.lineStart(l))
        let frac = line - Double(Int(line))
        if frac > 0 { editorView.scroll(by: CGSize(width: 0, height: CGFloat(frac) * editorView.style.rowHeight)) }
        editorView.needsDisplay = true
    }
}
