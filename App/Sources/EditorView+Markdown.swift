import AppKit
import EditorCore

/// Markdown editing aids (PLAN 6), active when the document's syntax is Markdown. The edits themselves are in
/// EditorCore (`MarkdownEditing.swift`).
extension EditorView {
    var isMarkdown: Bool { document.syntax == .markdown }

    /// Runs a Markdown edit; beeps when the document is read-only, or when the edit does not apply.
    private func markdownEdit(_ edit: () -> Bool) {
        guard isMarkdown, canEdit() else { return }
        if edit() { textChanged() } else { NSSound.beep() }
    }

    @objc func toggleBold(_ sender: Any?) { markdownEdit { buffer.toggleMarkdownWrap(.bold) } }
    @objc func toggleItalic(_ sender: Any?) { markdownEdit { buffer.toggleMarkdownWrap(.italic) } }
    @objc func toggleInlineCode(_ sender: Any?) { markdownEdit { buffer.toggleMarkdownWrap(.code) } }
    @objc func toggleLink(_ sender: Any?) { markdownEdit { buffer.toggleMarkdownLink() } }
    @objc func increaseHeadingLevel(_ sender: Any?) { markdownEdit { buffer.changeMarkdownHeadingLevel(by: 1) } }
    @objc func decreaseHeadingLevel(_ sender: Any?) { markdownEdit { buffer.changeMarkdownHeadingLevel(by: -1) } }
    @objc func toggleCheckbox(_ sender: Any?) { markdownEdit { buffer.toggleMarkdownCheckbox() } }

    /// Return in a list or quote; false: not handled (a plain new line follows).
    func markdownNewline() -> Bool {
        guard isMarkdown, document.isEditable, markedBytes == nil else { return false }
        guard buffer.markdownNewline(document.newlineStyle.bytes) else { return false }
        textChanged()
        return true
    }

    /// Tab / Shift-Tab on list items; false: not handled.
    func markdownIndent(outdent: Bool) -> Bool {
        guard isMarkdown, document.isEditable else { return false }
        guard buffer.markdownIndent(outdent: outdent) else { return false }
        textChanged()
        return true
    }

    /// Pasting a URL over a selection makes a link; false: not handled.
    func markdownPasteLink(_ s: String) -> Bool {
        guard isMarkdown, document.isEditable else { return false }
        let url = Array(s.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard buffer.pasteMarkdownLink(url) else { return false }
        textChanged()
        return true
    }

    static let markdownActions: Set<Selector> = [
        #selector(toggleBold(_:)), #selector(toggleItalic(_:)), #selector(toggleInlineCode(_:)), #selector(toggleLink(_:)),
        #selector(increaseHeadingLevel(_:)), #selector(decreaseHeadingLevel(_:)), #selector(toggleCheckbox(_:)),
    ]
}
