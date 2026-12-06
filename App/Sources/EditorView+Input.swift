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

    /// False (with a beep) when the document is read-only (NUL bytes, PLAN 3.9), still loading, or lost part of
    /// its source (PLAN 3.2).
    func canEdit() -> Bool {
        if !document.isEditable { NSSound.beep(); return false }
        return true
    }

    func textChanged() {
        goalX = nil
        resnapAnchor()
        revealCaret()
        startCaretBlink()
        NSAccessibility.post(element: self, notification: .valueChanged)
        onStateChange?()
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
        onStateChange?()
    }

    /// Replaces the selection with typed or pasted text (`kind` decides undo grouping).
    func replaceSelection(with bytes: [UInt8], kind: EditKind, name: String? = nil) {
        guard canEdit() else { return }
        buffer.replace(with: bytes, kind: kind, name: name)
        textChanged()
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard canEdit() else { markedBytes = nil; return }
        let range = targetRange(replacementRange)
        markedBytes = nil
        buffer.replace(range, with: Array(plainString(string).utf8), kind: .typing)
        textChanged()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard canEdit() else { return }
        let range = targetRange(replacementRange)
        let bytes = Array(plainString(string).utf8)
        let sel = byteRange(selectedRange, in: TextWindow(bytes: bytes, at: range.lowerBound))
        buffer.replace(range, with: bytes, kind: .typing, selectionAfter: Selection(anchor: sel.lowerBound, head: sel.upperBound))
        markedBytes = bytes.isEmpty ? nil : range.lowerBound..<(range.lowerBound + bytes.count)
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

    private static let noRange = NSRange(location: NSNotFound, length: 0)

    override func insertNewline(_ sender: Any?) {
        replaceSelection(with: document.newlineStyle.bytes, kind: .typing)
    }
    override func insertLineBreak(_ sender: Any?) { insertNewline(sender) }
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) { insertNewline(sender) }
    override func insertTab(_ sender: Any?) { insertText("\t", replacementRange: Self.noRange) }
    override func insertTabIgnoringFieldEditor(_ sender: Any?) { insertTab(sender) }
    override func deleteBackward(_ sender: Any?) { guard canEdit() else { return }; buffer.deleteBackward(); textChanged() }
    override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) { deleteBackward(sender) }
    override func deleteForward(_ sender: Any?) { guard canEdit() else { return }; buffer.deleteForward(); textChanged() }
    override func deleteWordBackward(_ sender: Any?) { deleteTo(buffer.wordStart(before: buffer.selection.head)) }
    override func deleteWordForward(_ sender: Any?) { deleteTo(buffer.wordEnd(after: buffer.selection.head)) }
    override func deleteToBeginningOfLine(_ sender: Any?) { deleteTo(currentLineStart()) }
    override func deleteToEndOfLine(_ sender: Any?) {
        let head = buffer.selection.head
        let end = lineBounds(currentLineStart()).end
        // At the end of a line, delete the line break (like NSTextView).
        deleteTo(end == head ? buffer.nextCaret(after: head) : end)
    }
    override func deleteToBeginningOfParagraph(_ sender: Any?) { deleteToBeginningOfLine(sender) }
    override func deleteToEndOfParagraph(_ sender: Any?) { deleteToEndOfLine(sender) }

    private func deleteTo(_ target: Int) {
        guard canEdit() else { return }
        buffer.delete(to: target)
        textChanged()
    }

    override func moveLeft(_ sender: Any?) { buffer.moveLeft(); selectionChanged() }
    override func moveRight(_ sender: Any?) { buffer.moveRight(); selectionChanged() }
    override func moveBackward(_ sender: Any?) { moveLeft(sender) }
    override func moveForward(_ sender: Any?) { moveRight(sender) }
    override func moveLeftAndModifySelection(_ sender: Any?) { buffer.moveLeft(extend: true); selectionChanged() }
    override func moveRightAndModifySelection(_ sender: Any?) { buffer.moveRight(extend: true); selectionChanged() }
    override func moveBackwardAndModifySelection(_ sender: Any?) { moveLeftAndModifySelection(sender) }
    override func moveForwardAndModifySelection(_ sender: Any?) { moveRightAndModifySelection(sender) }
    override func moveWordLeft(_ sender: Any?) { moveWord(forward: false, extend: false) }
    override func moveWordRight(_ sender: Any?) { moveWord(forward: true, extend: false) }
    override func moveWordBackward(_ sender: Any?) { moveWord(forward: false, extend: false) }
    override func moveWordForward(_ sender: Any?) { moveWord(forward: true, extend: false) }
    override func moveWordLeftAndModifySelection(_ sender: Any?) { moveWord(forward: false, extend: true) }
    override func moveWordRightAndModifySelection(_ sender: Any?) { moveWord(forward: true, extend: true) }
    override func moveWordBackwardAndModifySelection(_ sender: Any?) { moveWord(forward: false, extend: true) }
    override func moveWordForwardAndModifySelection(_ sender: Any?) { moveWord(forward: true, extend: true) }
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
    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) { moveToLineEdge(end: false, extend: true) }
    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) { moveToLineEdge(end: true, extend: true) }
    override func moveToBeginningOfParagraph(_ sender: Any?) { moveToLineEdge(end: false, extend: false) }
    override func moveToEndOfParagraph(_ sender: Any?) { moveToLineEdge(end: true, extend: false) }
    override func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) { moveToLineEdge(end: false, extend: true) }
    override func moveToEndOfParagraphAndModifySelection(_ sender: Any?) { moveToLineEdge(end: true, extend: true) }
    override func moveParagraphBackwardAndModifySelection(_ sender: Any?) { moveToLineEdge(end: false, extend: true) }
    override func moveParagraphForwardAndModifySelection(_ sender: Any?) { moveToLineEdge(end: true, extend: true) }
    override func moveToBeginningOfDocument(_ sender: Any?) { buffer.setCaret(0); selectionChanged() }
    override func moveToEndOfDocument(_ sender: Any?) { buffer.setCaret(tree.byteCount); selectionChanged() }
    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) { buffer.move(to: 0, extend: true); selectionChanged() }
    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) { buffer.move(to: tree.byteCount, extend: true); selectionChanged() }
    override func pageDown(_ sender: Any?) { moveVertically(visibleRowCount, extend: false) }
    override func pageUp(_ sender: Any?) { moveVertically(-visibleRowCount, extend: false) }
    override func pageDownAndModifySelection(_ sender: Any?) { moveVertically(visibleRowCount, extend: true) }
    override func pageUpAndModifySelection(_ sender: Any?) { moveVertically(-visibleRowCount, extend: true) }
    override func scrollPageDown(_ sender: Any?) { scroll(by: CGSize(width: 0, height: bounds.height * 0.9)); needsDisplay = true }
    override func scrollPageUp(_ sender: Any?) { scroll(by: CGSize(width: 0, height: -bounds.height * 0.9)); needsDisplay = true }
    override func scrollLineDown(_ sender: Any?) { scroll(by: CGSize(width: 0, height: style.rowHeight)); needsDisplay = true }
    override func scrollLineUp(_ sender: Any?) { scroll(by: CGSize(width: 0, height: -style.rowHeight)); needsDisplay = true }
    override func scrollToBeginningOfDocument(_ sender: Any?) { scrollTo(offset: 0) }
    override func scrollToEndOfDocument(_ sender: Any?) { scrollTo(offset: tree.byteCount) }
    override func centerSelectionInVisibleArea(_ sender: Any?) {
        scrollTo(offset: buffer.selection.head)
        scroll(by: CGSize(width: 0, height: -bounds.height / 2))
        needsDisplay = true
    }
    override func selectAll(_ sender: Any?) {
        buffer.selection = Selection(anchor: 0, head: tree.byteCount)
        selectionChanged()
    }
    override func selectLine(_ sender: Any?) { selectLine(at: buffer.selection.head); selectionChanged() }
    override func selectWord(_ sender: Any?) { selectWord(at: buffer.selection.head); selectionChanged() }
    override func cancelOperation(_ sender: Any?) {
        // Esc: let the window close the find bar.
        _ = NSApp.sendAction(#selector(MainWindowController.closeFindBar(_:)), to: nil, from: self)
    }

    private func moveWord(forward: Bool, extend: Bool) {
        let sel = buffer.selection
        if !extend && !sel.isEmpty {
            // Like NSTextView: a word move starts from the selection edge in the direction of travel.
            buffer.setCaret(forward ? sel.range.upperBound : sel.range.lowerBound)
        }
        let head = buffer.selection.head
        buffer.move(to: forward ? buffer.wordEnd(after: head) : buffer.wordStart(before: head), extend: extend)
        selectionChanged()
    }

    /// Selects the line containing `offset`, with its line break.
    private func selectLine(at offset: Int) {
        let start = tree.lineStart(containing: offset) ?? offset
        let (end, next) = lineBounds(start)
        buffer.selection = Selection(anchor: start, head: next ?? end)
    }

    private func selectWord(at offset: Int) {
        let r = buffer.wordRange(at: offset)
        buffer.selection = Selection(anchor: r.lowerBound, head: r.upperBound)
    }

    private func currentLineStart() -> Int {
        let head = buffer.selection.head
        return tree.lineStart(containing: head) ?? head
    }

    // MARK: Undo and clipboard

    @objc func undo(_ sender: Any?) {
        guard canEdit(), document.undo() else { return }
        markedBytes = nil
        textChanged()
    }

    @objc func redo(_ sender: Any?) {
        guard canEdit(), document.redo() else { return }
        markedBytes = nil
        textChanged()
    }

    /// Selection as a string for the pasteboard. Invalid UTF-8 bytes become U+FFFD there.
    private func selectedString() -> String? {
        let r = buffer.selection.range
        guard !r.isEmpty else { return nil }
        return String(decoding: tree.copyBytes(r), as: UTF8.self)
    }

    @objc func copy(_ sender: Any?) {
        guard let s = selectedString() else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }

    @objc func cut(_ sender: Any?) {
        guard canEdit(), !buffer.selection.isEmpty else { return }
        copy(sender)
        buffer.replace(with: [], kind: .other, name: "Cut")
        textChanged()
    }

    /// Pasted line breaks take the document's style (PLAN 3.9: new lines use the majority style).
    @objc func paste(_ sender: Any?) {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        replaceSelection(with: Array(s.utf8).normalizingLineEndings(to: document.newlineStyle), kind: .other, name: "Paste")
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = buffer.undoName.map { "Undo \($0)" } ?? "Undo"
            return buffer.canUndo && document.isEditable
        case #selector(redo(_:)):
            item.title = buffer.redoName.map { "Redo \($0)" } ?? "Redo"
            return buffer.canRedo && document.isEditable
        case #selector(copy(_:)):
            return !buffer.selection.isEmpty
        case #selector(cut(_:)):
            return !buffer.selection.isEmpty && document.isEditable
        case #selector(paste(_:)):
            return document.isEditable && NSPasteboard.general.availableType(from: [.string]) != nil
        default:
            return true
        }
    }

    private var visibleRowCount: Int { max(1, Int(bounds.height / style.rowHeight) - 1) }

    private func moveToLineEdge(end: Bool, extend: Bool) {
        let start = currentLineStart()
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
        switch event.clickCount {
        case 2: selectWord(at: o)
        case 3...: selectLine(at: o)
        default:
            buffer.move(to: o, extend: event.modifierFlags.contains(.shift))
        }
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
