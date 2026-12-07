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
        let bytes = Array(plainString(string).utf8)
        let hadMarked = markedBytes != nil
        markedBytes = nil
        if buffer.hasMultipleSelections {
            // PLAN 3.5: composition happens at the primary cursor and the committed text goes to every cursor. A
            // replacement range relative to the primary caret (press-and-hold accents) is mirrored relative to
            // each caret.
            let primary = buffer.selection
            if hadMarked || replacementRange.location == NSNotFound || !primary.isEmpty {
                buffer.replaceMirrored(primary: range, others: { $0.range }, with: bytes)
            } else {
                let lo = range.lowerBound - primary.head, hi = range.upperBound - primary.head, n = tree.byteCount
                buffer.replaceMirrored(primary: range, others: { s in
                    s.isEmpty ? min(n, max(0, s.head + lo))..<min(n, max(0, s.head + hi)) : s.range
                }, with: bytes)
            }
        } else {
            buffer.replace(range, with: bytes, kind: .typing)
        }
        textChanged()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard canEdit() else { return }
        let range = targetRange(replacementRange)
        let bytes = Array(plainString(string).utf8)
        let sel = byteRange(selectedRange, in: TextWindow(bytes: bytes, at: range.lowerBound))
        let after = Selection(anchor: sel.lowerBound, head: sel.upperBound)
        if buffer.hasMultipleSelections {
            buffer.replacePrimary(range, with: bytes, selectionAfter: after)
        } else {
            buffer.replace(range, with: bytes, kind: .typing, selectionAfter: after)
        }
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
        var rect = NSRect(x: textInset, y: 0, width: 0, height: style.rowHeight)
        if let r = row(containing: offset) {
            rect.origin = NSPoint(x: textInset + docX(r, offset) - scrollX, y: r.y)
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
        if markdownNewline() { return }
        replaceSelection(with: document.newlineStyle.bytes, kind: .typing)
    }
    override func insertLineBreak(_ sender: Any?) { insertNewline(sender) }
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) { insertNewline(sender) }
    override func insertTab(_ sender: Any?) {
        if markdownIndent(outdent: false) { return }
        insertText("\t", replacementRange: Self.noRange)
    }
    override func insertBacktab(_ sender: Any?) {
        if !markdownIndent(outdent: true) { NSSound.beep() }
    }
    override func insertTabIgnoringFieldEditor(_ sender: Any?) { insertTab(sender) }
    override func deleteBackward(_ sender: Any?) { guard canEdit() else { return }; buffer.deleteBackward(); textChanged() }
    override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) { deleteBackward(sender) }
    override func deleteForward(_ sender: Any?) { guard canEdit() else { return }; buffer.deleteForward(); textChanged() }
    override func deleteWordBackward(_ sender: Any?) { deleteTo { self.buffer.wordStart(before: $0) } }
    override func deleteWordForward(_ sender: Any?) { deleteTo { self.buffer.wordEnd(after: $0) } }
    override func deleteToBeginningOfLine(_ sender: Any?) { deleteTo { self.lineStart(of: $0) } }
    override func deleteToEndOfLine(_ sender: Any?) {
        deleteTo { h in
            let end = self.lineBounds(self.lineStart(of: h)).end
            // At the end of a line, delete the line break (like NSTextView).
            return end == h ? self.buffer.nextCaret(after: h) : end
        }
    }
    override func deleteToBeginningOfParagraph(_ sender: Any?) { deleteToBeginningOfLine(sender) }
    override func deleteToEndOfParagraph(_ sender: Any?) { deleteToEndOfLine(sender) }

    /// Deletes from every caret to `target(head)`, or every selection.
    private func deleteTo(_ target: (Int) -> Int) {
        guard canEdit() else { return }
        buffer.delete(to: target)
        textChanged()
    }

    func lineStart(of offset: Int) -> Int { tree.lineStart(containing: offset) ?? offset }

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
        // Esc: back to one cursor first, then let the window close the find bar.
        if buffer.hasMultipleSelections { return singleSelection(sender) }
        _ = NSApp.sendAction(#selector(MainWindowController.closeFindBar(_:)), to: nil, from: self)
    }

    private func moveWord(forward: Bool, extend: Bool) {
        buffer.moveSelections(extend: extend) { sel in
            // Like NSTextView: a word move starts from the selection edge in the direction of travel.
            let from = !extend && !sel.isEmpty ? (forward ? sel.range.upperBound : sel.range.lowerBound) : sel.head
            return forward ? self.buffer.wordEnd(after: from) : self.buffer.wordStart(before: from)
        }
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

    /// Selections as a string for the pasteboard, one per line with several cursors. Invalid UTF-8 bytes become
    /// U+FFFD there.
    private func selectedString() -> String? {
        let ranges = buffer.selections.all.map(\.range).filter { !$0.isEmpty }
        guard !ranges.isEmpty else { return nil }
        let nl = document.newlineStyle.bytes
        var bytes: [UInt8] = []
        for (i, r) in ranges.enumerated() {
            if i > 0 { bytes += nl }
            bytes += tree.copyBytes(r)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private var hasSelectedText: Bool { buffer.selections.all.contains { !$0.isEmpty } }

    @objc func copy(_ sender: Any?) {
        guard let s = selectedString() else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }

    @objc func cut(_ sender: Any?) {
        guard canEdit(), hasSelectedText else { return }
        copy(sender)
        buffer.deleteSelections(kind: .other, name: "Cut") { _ in nil }
        textChanged()
    }

    /// Pasted line breaks take the document's style (PLAN 3.9: new lines use the majority style). With several
    /// cursors and as many pasted lines, each cursor gets one line.
    @objc func paste(_ sender: Any?) {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        if markdownPasteLink(s) { return }
        let bytes = Array(s.utf8).normalizingLineEndings(to: document.newlineStyle)
        let n = buffer.selections.count
        if n > 1 {
            let nl = document.newlineStyle.bytes
            var parts = bytes.split(separator: nl.last!, omittingEmptySubsequences: false).map { Array($0) }
            if nl.count == 2 { parts = parts.map { $0.last == nl[0] ? Array($0.dropLast()) : $0 } }
            if parts.last?.isEmpty == true && parts.count == n + 1 { parts.removeLast() }
            if parts.count == n {
                guard canEdit() else { return }
                buffer.replaceSelections(withEach: parts, name: "Paste")
                return textChanged()
            }
        }
        replaceSelection(with: bytes, kind: .other, name: "Paste")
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
            return hasSelectedText
        case #selector(cut(_:)):
            return hasSelectedText && document.isEditable
        case #selector(singleSelection(_:)):
            return buffer.hasMultipleSelections
        case #selector(addNextOccurrence(_:)), #selector(selectAllOccurrences(_:)):
            return buffer.tree.byteCount > 0
        case #selector(paste(_:)):
            return document.isEditable && NSPasteboard.general.availableType(from: [.string]) != nil
        case let a? where Self.markdownActions.contains(a):
            return isMarkdown && document.isEditable
        default:
            return true
        }
    }

    private var visibleRowCount: Int { max(1, Int(bounds.height / style.rowHeight) - 1) }

    private func moveToLineEdge(end: Bool, extend: Bool) {
        buffer.moveSelections(extend: extend) { sel in
            let start = self.lineStart(of: sel.head)
            return end ? self.lineBounds(start).end : start
        }
        selectionChanged()
    }

    /// Moves `lines` lines down (negative: up), keeping the goal x. With several cursors each keeps its column in
    /// code points (no shaping per cursor).
    private func moveVertically(_ lines: Int, extend: Bool) {
        if buffer.hasMultipleSelections {
            buffer.moveSelections(extend: extend) { sel in self.verticalTarget(from: sel.head, lines: lines) ?? sel.head }
            return selectionChanged()
        }
        let head = buffer.selection.head
        var start = rowStart(containing: head) ?? head
        let x = goalX ?? docXOfCaret(lineStart: start, offset: head)
        var target: Int?
        for _ in 0..<abs(lines) {
            // A line bound unknown before the line index is ready leaves the caret where it is.
            if lines > 0 {
                guard let next = rowExtent(start).next else {
                    if tree.nextNewline(from: start) == .unknown { return }
                    target = tree.byteCount
                    break
                }
                start = next
            } else {
                guard start > 0 else { target = 0; break }
                guard let prev = rowStart(before: start) else { return }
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
        let segs = segments(lineStart: lineStart, lineEnd: rowExtent(lineStart).end, x0: approx, x1: approx)
        return docX(segs, lineStart: lineStart, offset)
    }

    /// Offset at document x in the row starting at `lineStart` (a line start, or a wrap point with wrap on).
    func offset(inLineStartingAt lineStart: Int, atDocX x: CGFloat) -> Int {
        let (end, next) = rowExtent(lineStart)
        if next == end, end > lineStart, wrapping {
            // A wrapped row: its end is the next row's start, so stop before its last character.
            let s = Segment(range: lineStart..<end, x: 0, shaped: shaper.shape(tree.copyBytes(lineStart..<end)))
            let o = s.range.lowerBound + s.shaped.byteOffset(atX: x)
            return o < end ? o : UTF8Util.codePointStart(at: end - 1, lower: lineStart) { self.tree.byte(at: $0) }
        }
        guard let s = segments(lineStart: lineStart, lineEnd: end, x0: x, x1: x).first else { return lineStart }
        return min(end, s.range.lowerBound + s.shaped.byteOffset(atX: x - s.x))
    }

    // MARK: Mouse

    /// Byte offset under a view point, from the last layout.
    func byteOffset(at p: NSPoint) -> Int? {
        guard !rows.isEmpty else { return nil }
        let r = rows.last { $0.y <= p.y } ?? rows[0]
        return offset(inLineStartingAt: r.lineStart, atDocX: p.x - textInset + scrollX)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        dragMode = .text
        if minimapWidth > 0, minimapRect.contains(p) {
            // A click outside the viewport box centers the clicked line. Dragging then moves the box like a
            // scroller knob, keeping the pointer where it grabbed it.
            var box = minimap.box(self)
            if tree.newlinesKnown, !(p.y >= box.y && p.y < box.y + box.height) {
                center(offset: tree.lineStart(minimap.line(at: p, in: self)))
                box = minimap.box(self)
            }
            dragMode = .minimap(grab: p.y - box.y)
            return
        }
        guard let o = byteOffset(at: p) else { return }
        let flags = event.modifierFlags
        if flags.contains(.option), event.clickCount == 1 {
            // Option-drag: column selection.
            dragMode = .column(start: p)
            buffer.setCaret(o)
        } else if flags.contains(.command), event.clickCount == 1 {
            buffer.addSelection(Selection(caret: o))      // Cmd-click adds a cursor
        } else {
            switch event.clickCount {
            case 2: selectWord(at: o)
            case 3...: selectLine(at: o)
            default: buffer.move(to: o, extend: flags.contains(.shift))
            }
        }
        selectionChanged()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .minimap(let grab):
            minimapDrag(p, grab: grab)
        case .column(let start):
            columnSelect(from: start, to: p)
            selectionChanged()
        case .text:
            guard let o = byteOffset(at: p) else { return }
            if buffer.hasMultipleSelections {
                // Extends the cursor added by Cmd-click.
                var all = buffer.selections.all
                let k = buffer.selections.primary
                all[k] = Selection(anchor: all[k].anchor, head: o)
                buffer.setSelections(all, primary: k)
            } else {
                buffer.move(to: o, extend: true)
            }
            selectionChanged()
        }
    }

    enum DragMode { case text, minimap(grab: CGFloat), column(start: NSPoint) }

    private func minimapDrag(_ p: NSPoint, grab: CGFloat) {
        guard tree.newlinesKnown else { return }
        let t = minimap.topLine(forBoxAt: p.y - grab, in: self)
        let line = Int(t)
        scrollTo(offset: tree.lineStart(line))
        scroll(by: CGSize(width: 0, height: ((t - Double(line)) * Double(style.rowHeight)).rounded(.down)))
        needsDisplay = true
    }

    /// One selection per visible row between the two points, at the same x on each (rows outside the view are
    /// not included; there are at most a screenful).
    private func columnSelect(from a: NSPoint, to b: NSPoint) {
        guard !rows.isEmpty else { return }
        func rowIndex(_ y: CGFloat) -> Int { min(rows.count - 1, max(0, rows.lastIndex { $0.y <= y } ?? 0)) }
        let r0 = rowIndex(a.y), r1 = rowIndex(b.y)
        let xa = a.x - textInset + scrollX, xb = b.x - textInset + scrollX
        var sels: [Selection] = []
        for k in min(r0, r1)...max(r0, r1) {
            let r = rows[k]
            sels.append(Selection(anchor: offset(inLineStartingAt: r.lineStart, atDocX: xa),
                                  head: offset(inLineStartingAt: r.lineStart, atDocX: xb)))
        }
        buffer.setSelections(sels, primary: r1 >= r0 ? sels.count - 1 : 0)
    }

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
}

/// Lets the command palette validate editor commands as the menu does (`validateMenuItem` above).
extension EditorView: NSMenuItemValidation {}
