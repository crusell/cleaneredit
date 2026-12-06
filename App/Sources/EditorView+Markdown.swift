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
        markedBytes == nil && markdownKey { buffer.markdownNewline(document.newlineStyle.bytes) }
    }

    /// Tab / Shift-Tab on list items; false: not handled.
    func markdownIndent(outdent: Bool) -> Bool { markdownKey { buffer.markdownIndent(outdent: outdent) } }

    /// Pasting a URL over a selection makes a link; false: not handled.
    func markdownPasteLink(_ s: String) -> Bool {
        markdownKey { buffer.pasteMarkdownLink(Array(s.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) }
    }

    /// Runs a Markdown edit that replaces a plain key's behaviour; false: not Markdown, read-only, or not handled.
    private func markdownKey(_ edit: () -> Bool) -> Bool {
        guard isMarkdown, document.isEditable, edit() else { return false }
        textChanged()
        return true
    }

    static let markdownActions: Set<Selector> = [
        #selector(toggleBold(_:)), #selector(toggleItalic(_:)), #selector(toggleInlineCode(_:)), #selector(toggleLink(_:)),
        #selector(increaseHeadingLevel(_:)), #selector(decreaseHeadingLevel(_:)), #selector(toggleCheckbox(_:)),
    ]
}
