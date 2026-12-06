import AppKit
import EditorCore

/// Text-area accessibility (PLAN 3.6) over the same sliding window as text input. Line numbers are relative to
/// the window. Whether VoiceOver is comfortable with this is a Phase 0 manual check.
extension EditorView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityRoleDescription() -> String? { NSAccessibility.Role.textArea.description(with: nil) }
    override func accessibilityLabel() -> String? { document.displayName }
    override func accessibilityValue() -> Any? { inputWindow().string }
    override func accessibilityNumberOfCharacters() -> Int { inputWindow().length }
    override func accessibilitySelectedTextRange() -> NSRange { selectedRange() }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        let r = byteRange(range, in: inputWindow())
        buffer.selection = Selection(anchor: r.lowerBound, head: r.upperBound)
        selectionChanged()
    }

    override func accessibilitySelectedText() -> String? { accessibilityString(for: selectedRange()) }

    override func accessibilityString(for range: NSRange) -> String? {
        let w = inputWindow()
        return String(decoding: w.utf16[clampedUnits(range, in: w)], as: UTF16.self)
    }

    override func accessibilityInsertionPointLineNumber() -> Int { accessibilityLine(for: selectedRange().location) }

    override func accessibilityLine(for index: Int) -> Int {
        let w = inputWindow()
        return w.utf16[0..<min(max(0, index), w.length)].reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        let u = inputWindow().utf16
        var start = 0, current = 0
        while current < line, let nl = u[start...].firstIndex(of: 10) { start = nl + 1; current += 1 }
        guard current == line else { return NSRange(location: NSNotFound, length: 0) }
        let end = u[start...].firstIndex(of: 10).map { $0 + 1 } ?? u.count
        return NSRange(location: start, length: end - start)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect { firstRect(forCharacterRange: range, actualRange: nil) }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        let w = inputWindow()
        guard let first = rows.first, let last = rows.last else { return NSRange(location: 0, length: 0) }
        let lo = w.utf16Offset(forByte: first.lineStart), hi = w.utf16Offset(forByte: last.lineEnd)
        return NSRange(location: lo, length: max(0, hi - lo))
    }
}
