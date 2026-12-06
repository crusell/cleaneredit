import AppKit
import EditorCore

/// Multiple-cursor commands (PLAN 3.1, 8 Phase 4), Sublime-style.
extension EditorView {
    /// Most selections a command creates; more would make every keystroke proportional to them.
    static let maxSelections = 100_000

    @objc func singleSelection(_ sender: Any?) {
        buffer.selection = buffer.selection
        selectionChanged()
    }

    /// Offset `lines` lines below (negative: above) `offset`, at the same column in code points. Nil if the line
    /// bounds are not known yet (giant line before the line index is ready).
    func verticalTarget(from offset: Int, lines: Int) -> Int? {
        var start = lineStart(of: offset)
        let col = offset - start <= EditBuffer.columnScanLimit ? tree.scalarCount(start..<offset) : offset - start
        for _ in 0..<abs(lines) {
            if lines > 0 {
                guard let next = lineBounds(start).next else { return tree.nextNewline(from: start) == .unknown ? nil : tree.byteCount }
                start = next
            } else {
                guard start > 0, let prev = tree.lineStart(containing: start - 1) else { return 0 }
                start = prev
            }
        }
        return self.offset(inLineStartingAt: start, column: col)
    }

    /// Offset of code point column `col` in the line at `start`, or the line end.
    func offset(inLineStartingAt start: Int, column col: Int) -> Int {
        let end = lineBounds(start).end
        var count = 0, pos = start
        var found = false
        tree.forEachChunk(in: start..<end) { chunk in
            for b in chunk {
                if !UTF8Util.isContinuation(b) {
                    if count == col { found = true; return false }
                    count += 1
                }
                pos += 1
            }
            return true
        }
        return found ? pos : end
    }

    @objc func addCursorAbove(_ sender: Any?) { addCursor(lines: -1) }
    @objc func addCursorBelow(_ sender: Any?) { addCursor(lines: 1) }

    /// Adds a caret on the line above the topmost (or below the bottommost) cursor, at its column.
    private func addCursor(lines: Int) {
        let sels = buffer.selections.all
        let from = lines < 0 ? sels.first!.head : sels.last!.head
        guard let target = verticalTarget(from: from, lines: lines), lineStart(of: target) != lineStart(of: from) else {
            return NSSound.beep()
        }
        buffer.addSelection(Selection(caret: target))
        selectionChanged()
    }

    /// Splits each selection into one selection per line (Shift-Cmd-L).
    @objc func splitSelectionIntoLines(_ sender: Any?) {
        var out: [Selection] = []
        for s in buffer.selections.all {
            guard !s.isEmpty else { out.append(s); continue }
            var start = s.range.lowerBound
            while start < s.range.upperBound {
                let (end, next) = lineBounds(start)
                out.append(Selection(anchor: start, head: min(end, s.range.upperBound)))
                if out.count > Self.maxSelections { return NSSound.beep() }
                guard let next else { break }
                start = next
            }
        }
        guard !out.isEmpty else { return }
        buffer.setSelections(out, primary: out.count - 1)
        selectionChanged()
    }

    /// The primary selection's text, after selecting the word at the caret if it is empty. Nil when it only
    /// selected the word (that is the first step of Cmd-D).
    private func occurrenceNeedle() -> [UInt8]? {
        let sel = buffer.selection
        if sel.isEmpty {
            let r = buffer.wordRange(at: sel.head)
            guard !r.isEmpty else { NSSound.beep(); return nil }
            var all = buffer.selections.all
            all[buffer.selections.primary] = Selection(anchor: r.lowerBound, head: r.upperBound)
            buffer.setSelections(all, primary: buffer.selections.primary)
            selectionChanged()
            return nil
        }
        guard sel.range.count <= 4096 else { NSSound.beep(); return nil }
        return tree.copyBytes(sel.range)
    }

    /// Cmd-D: selects the word at the caret, then adds the next occurrence of the selected text as a new cursor.
    /// The search runs off the main thread (PLAN 3.12) and applies only if nothing changed meanwhile.
    @objc func addNextOccurrence(_ sender: Any?) {
        guard let needle = occurrenceNeedle() else { return }
        let tree = self.tree, version = buffer.version, doc = document
        let selections = buffer.selections
        let from = selections.all.map(\.range.upperBound).max() ?? 0
        occurrenceTask?.cancel()
        occurrenceTask = Task.detached(priority: .userInitiated) { [weak self] in
            let search = LiteralSearch(needle)
            // Skip occurrences already selected (wrapping around).
            var at = from
            var found: Range<Int>?
            for _ in 0..<selections.count + 1 {
                guard let r = search.next(in: tree, from: at) else { break }
                if !selections.all.contains(where: { $0.range == r }) { found = r; break }
                at = r.upperBound
            }
            await MainActor.run {
                guard let self, !Task.isCancelled, self.document === doc, doc.buffer.version == version,
                      doc.buffer.selections == selections else { return }
                guard let found else { return NSSound.beep() }
                self.buffer.addSelection(Selection(anchor: found.lowerBound, head: found.upperBound))
                self.selectionChanged()
            }
        }
    }

    /// Ctrl-Cmd-G: a selection on every occurrence of the selected text (or the word at the caret).
    @objc func selectAllOccurrences(_ sender: Any?) {
        let sel = buffer.selection
        let needle: [UInt8]
        if sel.isEmpty {
            let r = buffer.wordRange(at: sel.head)
            guard !r.isEmpty else { return NSSound.beep() }
            needle = tree.copyBytes(r)
        } else {
            guard sel.range.count <= 4096 else { return NSSound.beep() }
            needle = tree.copyBytes(sel.range)
        }
        let search = try? TextSearch(SearchQuery(String(decoding: needle, as: UTF8.self)))
        guard let search else { return NSSound.beep() }
        selectMatches(of: search)
    }

    /// Selects every match of `search` (find bar "Select All"), at most `maxSelections`.
    func selectMatches(of search: TextSearch, done: (@MainActor @Sendable (Int?) -> Void)? = nil) {
        let tree = self.tree, version = buffer.version, doc = document
        let head = buffer.selection.head
        occurrenceTask?.cancel()
        occurrenceTask = Task.detached(priority: .userInitiated) { [weak self] in
            let matches = try? await search.allMatches(in: tree, limit: Self.maxSelections)
            await MainActor.run {
                guard let self, !Task.isCancelled, self.document === doc, doc.buffer.version == version else { return }
                guard let matches = matches ?? nil, !matches.isEmpty else { NSSound.beep(); done?(nil); return }
                let sels = matches.map { Selection(anchor: $0.lowerBound, head: $0.upperBound) }
                // The primary is the first match at or after the caret.
                let p = matches.firstIndex { $0.lowerBound >= head } ?? 0
                self.buffer.setSelections(sels, primary: p)
                self.selectionChanged()
                done?(matches.count)
            }
        }
    }
}
