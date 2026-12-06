import AppKit
import EditorCore

/// Keyboard, IME and mouse input (PLAN 3.5). `NSTextInputClient` sees a sliding UTF-16 window around the caret
/// as the whole document; `TextWindow` maps its ranges to bytes.
extension EditorView: @MainActor NSTextInputClient {
    static let inputWindowRadius = 4096
    static let comfortMargin = 256

    /// The window IME ranges refer to. While composing, its start stays fixed so ranges remain consistent.
    func inputWindow() -> TextWindow {
        let head = buffer.selection.head
        let lower: Int
        if let w = cachedInputWindow, markedBytes != nil || comfortable(w, head) {
            if cachedInputVersion == buffer.version { return w }
            lower = w.range.lowerBound
        } else {
            lower = head - Self.inputWindowRadius
        }
        let w = TextWindow(tree: tree, from: lower, maxLength: Self.inputWindowRadius * 2)
        cachedInputWindow = w
        cachedInputVersion = buffer.version
        return w
    }

    private func comfortable(_ w: TextWindow, _ head: Int) -> Bool {
        guard w.range.contains(head) || head == w.range.upperBound else { return false }
        return (head - w.range.lowerBound >= Self.comfortMargin || w.range.lowerBound == 0)
            && (w.range.upperBound - head >= Self.comfortMargin || w.range.upperBound == tree.byteCount)
    }

    func byteRange(_ r: NSRange, in w: TextWindow) -> Range<Int> {
        w.byteOffset(forUTF16: r.location)..<w.byteOffset(forUTF16: r.location + r.length)
    }

    func utf16Range(_ bytes: Range<Int>, in w: TextWindow) -> NSRange {
        let lo = w.utf16Offset(forByte: bytes.lowerBound)
        return NSRange(location: lo, length: w.utf16Offset(forByte: bytes.upperBound) - lo)
    }

    /// `r` clamped to the window, as UTF-16 unit indices.
    func clampedUnits(_ r: NSRange, in w: TextWindow) -> Range<Int> {
        let lo = min(max(0, r.location), w.length)
        return lo..<min(w.length, lo + max(0, r.length))
    }

    /// Bytes an insertion replaces: the marked text, else `replacementRange`, else the selection.
    private func targetRange(_ replacementRange: NSRange) -> Range<Int> {
        if let m = markedBytes { return m }
        if replacementRange.location != NSNotFound { return byteRange(replacementRange, in: inputWindow()) }
        return buffer.selection.range
    }

    private func plainString(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    // MARK: Editing entry points

    func textChanged() {
        goalX = nil
        resnapAnchor()
        revealCaret()
        startCaretBlink()
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    func selectionChanged(keepGoal: Bool = false) {
        if !keepGoal { goalX = nil }
        if markedBytes != nil {
            markedBytes = nil
            inputContext?.discardMarkedText()
        }
        revealCaret()
        startCaretBlink()
        inputContext?.invalidateCharacterCoordinates()
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let range = targetRange(replacementRange)
        markedBytes = nil
        buffer.replace(range, with: Array(plainString(string).utf8))
        textChanged()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let range = targetRange(replacementRange)
        let bytes = Array(plainString(string).utf8)
        buffer.replace(range, with: bytes)
        markedBytes = bytes.isEmpty ? nil : range.lowerBound..<(range.lowerBound + bytes.count)
        let sel = byteRange(selectedRange, in: TextWindow(bytes: bytes, at: range.lowerBound))
        buffer.selection = Selection(anchor: sel.lowerBound, head: sel.upperBound)
        textChanged()
    }

    func unmarkText() {
        markedBytes = nil
        needsDisplay = true
    }

    func selectedRange() -> NSRange { utf16Range(buffer.selection.range, in: inputWindow()) }

    func markedRange() -> NSRange {
        guard let m = markedBytes else { return NSRange(location: NSNotFound, length: 0) }
        return utf16Range(m, in: inputWindow())
    }

    func hasMarkedText() -> Bool { markedBytes != nil }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let w = inputWindow()
        let units = clampedUnits(range, in: w)
        actualRange?.pointee = NSRange(units)
        return NSAttributedString(string: String(decoding: w.utf16[units], as: UTF16.self),
                                  attributes: [.font: style.font as NSFont])
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let w = inputWindow()
        let offset = w.byteOffset(forUTF16: range.location)
        actualRange?.pointee = range
        var rect = NSRect(x: Self.textInset, y: 0, width: 0, height: style.rowHeight)
        if let r = row(containing: offset) {
            rect.origin = NSPoint(x: Self.textInset + docX(r, offset) - scrollX, y: r.y)
            let endOffset = w.byteOffset(forUTF16: range.location + range.length)
            if endOffset <= r.lineEnd { rect.size.width = max(0, docX(r, endOffset) - docX(r, offset)) }
        }
        guard let window else { return .zero }
        return window.convertToScreen(convert(rect, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return NSNotFound }
        let p = convert(window.convertPoint(fromScreen: point), from: nil)
        guard let offset = byteOffset(at: p) else { return NSNotFound }
        let w = inputWindow()
        return w.range.contains(offset) || offset == w.range.upperBound ? w.utf16Offset(forByte: offset) : NSNotFound
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        if inputContext?.handleEvent(event) != true { super.keyDown(with: event) }
    }

    /// Standard key bindings (including the user's DefaultKeyBinding.dict) arrive here as selectors.
    override func doCommand(by selector: Selector) {
        if selector != #selector(doCommand(by:)), responds(to: selector) { perform(selector, with: nil) }
    }

    override func insertNewline(_ sender: Any?) { insertText("\n", replacementRange: NSRange(location: NSNotFound, length: 0)) }
    override func insertTab(_ sender: Any?) { insertText("\t", replacementRange: NSRange(location: NSNotFound, length: 0)) }
    override func deleteBackward(_ sender: Any?) { buffer.deleteBackward(); textChanged() }
    override func deleteForward(_ sender: Any?) { buffer.deleteForward(); textChanged() }
    override func moveLeft(_ sender: Any?) { buffer.moveLeft(); selectionChanged() }
    override func moveRight(_ sender: Any?) { buffer.moveRight(); selectionChanged() }
    override func moveLeftAndModifySelection(_ sender: Any?) { buffer.moveLeft(extend: true); selectionChanged() }
    override func moveRightAndModifySelection(_ sender: Any?) { buffer.moveRight(extend: true); selectionChanged() }
    override func moveUp(_ sender: Any?) { moveVertically(-1, extend: false) }
    override func moveDown(_ sender: Any?) { moveVertically(1, extend: false) }
    override func moveUpAndModifySelection(_ sender: Any?) { moveVertically(-1, extend: true) }
    override func moveDownAndModifySelection(_ sender: Any?) { moveVertically(1, extend: true) }
    override func moveToBeginningOfLine(_ sender: Any?) { moveToLineEdge(end: false, extend: false) }
    override func moveToEndOfLine(_ sender: Any?) { moveToLineEdge(end: true, extend: false) }
    override func moveToLeftEndOfLine(_ sender: Any?) { moveToLineEdge(end: false, extend: false) }
    override func moveToRightEndOfLine(_ sender: Any?) { moveToLineEdge(end: true, extend: false) }
    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) { moveToLineEdge(end: false, extend: true) }
    override func moveToEndOfLineAndModifySelection(_ sender: Any?) { moveToLineEdge(end: true, extend: true) }
    override func moveToBeginningOfDocument(_ sender: Any?) { buffer.setCaret(0); selectionChanged() }
    override func moveToEndOfDocument(_ sender: Any?) { buffer.setCaret(tree.byteCount); selectionChanged() }
    override func pageDown(_ sender: Any?) { moveVertically(visibleRowCount, extend: false) }
    override func pageUp(_ sender: Any?) { moveVertically(-visibleRowCount, extend: false) }
    override func scrollPageDown(_ sender: Any?) { scroll(by: CGSize(width: 0, height: bounds.height * 0.9)); needsDisplay = true }
    override func scrollPageUp(_ sender: Any?) { scroll(by: CGSize(width: 0, height: -bounds.height * 0.9)); needsDisplay = true }
    override func selectAll(_ sender: Any?) {
        buffer.selection = Selection(anchor: 0, head: tree.byteCount)
        selectionChanged()
    }

    private var visibleRowCount: Int { max(1, Int(bounds.height / style.rowHeight) - 1) }

    private func moveToLineEdge(end: Bool, extend: Bool) {
        let head = buffer.selection.head
        let start = tree.lineStart(containing: head) ?? head
        buffer.move(to: end ? lineBounds(start).end : start, extend: extend)
        selectionChanged()
    }

    /// Moves `lines` lines down (negative: up), keeping the goal x.
    private func moveVertically(_ lines: Int, extend: Bool) {
        let head = buffer.selection.head
        var start = tree.lineStart(containing: head) ?? head
        let x = goalX ?? docXOfCaret(lineStart: start, offset: head)
        var target: Int?
        for _ in 0..<abs(lines) {
            // A line bound unknown before the line index is ready leaves the caret where it is.
            if lines > 0 {
                guard let next = lineBounds(start).next else {
                    if tree.nextNewline(from: start) == .unknown { return }
                    target = tree.byteCount
                    break
                }
                start = next
            } else {
                guard start > 0 else { target = 0; break }
                guard let prev = tree.lineStart(containing: start - 1) else { return }
                start = prev
            }
        }
        let offset = target ?? offset(inLineStartingAt: start, atDocX: x)
        buffer.move(to: offset, extend: extend)
        goalX = x
        selectionChanged(keepGoal: true)
    }

    private func docXOfCaret(lineStart: Int, offset: Int) -> CGFloat {
        let approx = CGFloat(offset - lineStart) * style.advance
        let segs = segments(lineStart: lineStart, lineEnd: lineBounds(lineStart).end, x0: approx, x1: approx)
        return docX(segs, lineStart: lineStart, offset)
    }

    func offset(inLineStartingAt lineStart: Int, atDocX x: CGFloat) -> Int {
        let end = lineBounds(lineStart).end
        guard let s = segments(lineStart: lineStart, lineEnd: end, x0: x, x1: x).first else { return lineStart }
        return min(end, s.range.lowerBound + s.shaped.byteOffset(atX: x - s.x))
    }

    // MARK: Mouse

    /// Byte offset under a view point, from the last layout.
    func byteOffset(at p: NSPoint) -> Int? {
        guard !rows.isEmpty else { return nil }
        let r = rows.last { $0.y <= p.y } ?? rows[0]
        return offset(inLineStartingAt: r.lineStart, atDocX: p.x - Self.textInset + scrollX)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let o = byteOffset(at: convert(event.locationInWindow, from: nil)) else { return }
        buffer.move(to: o, extend: event.modifierFlags.contains(.shift))
        selectionChanged()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let o = byteOffset(at: convert(event.locationInWindow, from: nil)) else { return }
        buffer.move(to: o, extend: true)
        selectionChanged()
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
}
