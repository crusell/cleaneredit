import AppKit
import EditorCore

/// Text-area accessibility (PLAN 3.6) over the same sliding window as text input (`inputWindow()`, about 8 KB
/// around the caret): VoiceOver sees that window as the whole value. Line numbers and ranges are relative to it;
/// moving the caret slides the window, and value and selection changes are announced (EditorView+Input).
extension EditorView {
    override func isAccessibilityElement() -> Bool { true }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityRoleDescription() -> String? { NSAccessibility.Role.textArea.description(with: nil) }
    override func accessibilityLabel() -> String? { document.displayName }
    override func accessibilityValue() -> Any? { inputWindow().string }
    override func accessibilityNumberOfCharacters() -> Int { inputWindow().length }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }

    /// Editing through accessibility (Voice Control, Switch Control): replaces the window's text, as one edit.
    override func setAccessibilityValue(_ value: Any?) {
        guard let s = value as? String, canEdit() else { return }
        let w = inputWindow()
        buffer.replace(w.range, with: Array(s.utf8), kind: .other, name: "Typing")
        textChanged()
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(setAccessibilityValue(_:)) || selector == #selector(setAccessibilitySelectedText(_:)) {
            return document.isEditable
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilitySelectedTextRange() -> NSRange { selectedRange() }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        let r = byteRange(range, in: inputWindow())
        buffer.selection = Selection(anchor: r.lowerBound, head: r.upperBound)
        selectionChanged()
    }

    override func accessibilitySelectedTextRanges() -> [NSValue]? {
        let w = inputWindow()
        return buffer.selections.all.map { NSValue(range: utf16Range($0.range, in: w)) }
    }

    override func accessibilitySelectedText() -> String? { accessibilityString(for: selectedRange()) }

    /// Replaces the selection (dictation, Voice Control "replace").
    override func setAccessibilitySelectedText(_ text: String?) {
        replaceSelection(with: Array((text ?? "").utf8), kind: .other, name: "Typing")
    }

    override func accessibilityString(for range: NSRange) -> String? {
        let w = inputWindow()
        return String(decoding: w.utf16[clampedUnits(range, in: w)], as: UTF16.self)
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        accessibilityString(for: range).map { NSAttributedString(string: $0, attributes: [.font: style.font as NSFont]) }
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        let w = inputWindow()
        return w.line(forUTF16: w.utf16Offset(forByte: buffer.selection.head))
    }

    override func accessibilityLine(for index: Int) -> Int { inputWindow().line(forUTF16: index) }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        inputWindow().utf16Range(forLine: line).map { NSRange($0) } ?? NSRange(location: NSNotFound, length: 0)
    }

    /// The composed character (grapheme cluster) at `index`.
    override func accessibilityRange(for index: Int) -> NSRange {
        let w = inputWindow()
        let b = w.byteOffset(forUTF16: index)
        guard b < w.range.upperBound else { return NSRange(location: w.length, length: 0) }
        let end = w.nextGrapheme(afterByte: b)
        let start = w.previousGrapheme(beforeByte: end)
        return utf16Range(start..<end, in: w)
    }

    /// Text style runs: the editor uses one font, so a run is the line.
    override func accessibilityStyleRange(for index: Int) -> NSRange { accessibilityRange(forLine: accessibilityLine(for: index)) }

    override func accessibilityRange(for point: NSPoint) -> NSRange {
        let i = characterIndex(for: point)
        return i == NSNotFound ? NSRange(location: NSNotFound, length: 0) : NSRange(location: i, length: 0)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect { firstRect(forCharacterRange: range, actualRange: nil) }

    /// The rows on screen, clipped to the window.
    override func accessibilityVisibleCharacterRange() -> NSRange {
        let w = inputWindow()
        guard let first = rows.first, let last = rows.last else { return NSRange(location: 0, length: 0) }
        let lo = w.utf16Offset(forByte: first.lineStart), hi = w.utf16Offset(forByte: last.lineEnd)
        return NSRange(location: lo, length: max(0, hi - lo))
    }
}
