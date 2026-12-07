import AppKit
import EditorCore

/// Find in files (PLAN 3.11), shown in a results tab: query fields on top, results grouped by file below.
/// Results are compact (`FileMatches`: byte ranges and line numbers); a row's preview line is read only when the
/// row is shown (off the main thread for files, from the buffer for open documents) and cached for visible rows.
/// One flat table: a header row per file, then its matches.
@MainActor
final class FindInFilesView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let findField = NSTextField()
    let replaceField = NSTextField()
    let regexBox = NSButton(checkboxWithTitle: "Regex", target: nil, action: nil)
    let caseBox = NSButton(checkboxWithTitle: "Match Case", target: nil, action: nil)
    let skipLargeBox = NSButton(checkboxWithTitle: "Skip Large Files", target: nil, action: nil)
    let findButton = NSButton(title: "Find", target: nil, action: nil)
    let replaceButton = NSButton(title: "Replace All…", target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    let table = NSTableView()
    private let scroll = NSScrollView()

    /// The search the results belong to.
    private(set) var search: TextSearch?
    private(set) var results: [FileMatches] = []
    /// Relative paths of the files in `results`, in one arena (the folder index snapshot is not kept: it would
    /// stop sharing storage with the live index at its next change).
    private var pathArena: [UInt8] = []
    private var pathEnds: [Int] = []
    /// First row of each file's header; rows of file k are `rowStarts[k] ..< rowStarts[k] + 1 + matches`.
    private var rowStarts: [Int] = []
    private var rowCount = 0
    /// Matches in `results` (each file has one header row plus a row per match).
    var matchCount: Int { rowCount - results.count }
    private var previews: [Int: NSAttributedString] = [:]
    private var pendingPreviews: Set<Int> = []
    private(set) var generation = 0
    private var task: Task<Void, Never>?
    private(set) var isSearching = false

    var onFind: (() -> Void)?
    var onReplaceAll: (() -> Void)?
    /// A match row was activated: file path (relative), byte range.
    var onOpenMatch: ((String, Range<Int>) -> Void)?
    /// Open document text for a relative path, for previews (nil: read the file).
    var bufferText: ((String) -> PieceTree?)?
    /// Absolute path of a relative one.
    var absolutePath: ((String) -> String)?
    /// Called when a search finishes (tests, measurements): summary and elapsed ms.
    var onFinish: ((FindInFiles.Summary, Double) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        findField.placeholderString = "Find in folder"
        replaceField.placeholderString = "Replace with"
        for f in [findField, replaceField] {
            f.delegate = self
            f.bezelStyle = .roundedBezel
            addSubview(f)
        }
        findButton.target = self
        findButton.action = #selector(findPressed(_:))
        findButton.keyEquivalent = "\r"
        replaceButton.target = self
        replaceButton.action = #selector(replacePressed(_:))
        caseBox.state = .on
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        for v in [regexBox, caseBox, skipLargeBox, findButton, replaceButton, status] as [NSView] { addSubview(v) }
        let column = NSTableColumn(identifier: .init("result"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.usesAutomaticRowHeights = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked(_:))
        table.setAccessibilityLabel("Find results")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        addSubview(scroll)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, top = bounds.height
        let fieldW = max(120, (w - 360) / 2)
        findField.frame = NSRect(x: 10, y: top - 34, width: fieldW, height: 24)
        replaceField.frame = NSRect(x: 20 + fieldW, y: top - 34, width: fieldW, height: 24)
        findButton.frame = NSRect(x: 30 + 2 * fieldW, y: top - 35, width: 70, height: 26)
        replaceButton.frame = NSRect(x: 105 + 2 * fieldW, y: top - 35, width: 110, height: 26)
        regexBox.frame = NSRect(x: 10, y: top - 60, width: 70, height: 20)
        caseBox.frame = NSRect(x: 85, y: top - 60, width: 100, height: 20)
        skipLargeBox.frame = NSRect(x: 190, y: top - 60, width: 130, height: 20)
        status.frame = NSRect(x: 330, y: top - 60, width: max(0, w - 340), height: 18)
        scroll.frame = NSRect(x: 0, y: 0, width: w, height: max(0, top - 68))
        table.tableColumns.first?.width = scroll.contentSize.width
    }

    var query: SearchQuery {
        SearchQuery(findField.stringValue, isRegex: regexBox.state == .on, caseSensitive: caseBox.state == .on)
    }

    var replacement: ReplacementTemplate {
        regexBox.state == .on ? ReplacementTemplate(regex: replaceField.stringValue) : ReplacementTemplate(literal: replaceField.stringValue)
    }

    @objc private func findPressed(_ sender: Any?) { onFind?() }
    @objc private func replacePressed(_ sender: Any?) { onReplaceAll?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { onFind?(); return true }
        return false
    }

    // MARK: Running

    /// Starts a search of `files` under `root`; open documents' text comes from `buffers` (unsaved edits count).
    func run(_ search: TextSearch, root: String, files: PathList, buffers: [String: PieceTree]) {
        cancel()
        generation += 1
        let gen = generation
        self.search = search
        results = []
        pathArena = []
        pathEnds = []
        rowStarts = []
        rowCount = 0
        previews = [:]
        pendingPreviews = []
        table.reloadData()
        isSearching = true
        status.stringValue = "Searching \(files.count) files…"
        var options = FindInFiles.Options()
        options.skipLargeFiles = skipLargeBox.state == .on
        let start = Perf.now()
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let state = Perf.signposter.beginInterval("FindInFiles")
            let result: Result<FindInFiles.Summary, PCRE2Regex.Error>
            do throws(PCRE2Regex.Error) {
                result = .success(try await FindInFiles.run(search, root: root, files: files, buffers: buffers,
                                                            options: options) { batch in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.generation == gen else { return }
                            self.append(batch, paths: batch.map { files.bytes($0.file) })
                        }
                    }
                })
            } catch {
                result = .failure(error)
            }
            Perf.signposter.endInterval("FindInFiles", state)
            let ms = Perf.ms(Perf.now() - start)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    self.isSearching = false
                    switch result {
                    case .success(let s):
                        self.status.stringValue = Self.describe(s, ms: ms)
                        self.onFinish?(s, ms)
                    case .failure(let e):
                        self.status.stringValue = MainWindowController.message(e)
                        self.onFinish?(FindInFiles.Summary(), ms)
                    }
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if isSearching { status.stringValue = "Cancelled" }
        isSearching = false
    }

    static func describe(_ s: FindInFiles.Summary, ms: Double) -> String {
        var t = s.matches == 0 ? "No matches" : "\(s.matches) match\(s.matches == 1 ? "" : "es") in \(s.filesMatched) file\(s.filesMatched == 1 ? "" : "s")"
        if s.limitReached { t += " (stopped at the limit)" }
        if s.cancelled { t += " (cancelled)" }
        var skipped: [String] = []
        if s.skippedBinary > 0 { skipped.append("\(s.skippedBinary) binary") }
        if s.skippedLarge > 0 { skipped.append("\(s.skippedLarge) large") }
        if !skipped.isEmpty { t += "; skipped " + skipped.joined(separator: ", ") }
        return t + String(format: "   %.0f ms", ms)
    }

    private func append(_ batch: [FileMatches], paths: [[UInt8]]) {
        let first = rowCount
        for p in paths {
            pathArena += p
            pathEnds.append(pathArena.count)
        }
        for m in batch {
            rowStarts.append(rowCount)
            rowCount += 1 + m.ranges.count
            results.append(m)
        }
        table.insertRows(at: IndexSet(first..<rowCount), withAnimation: [])
        if isSearching { status.stringValue = "\(matchCount)+ matches…" }
    }

    /// The file and match (nil for the header) of `row`.
    func locate(_ row: Int) -> (file: Int, match: Int?)? {
        guard row >= 0, row < rowCount else { return nil }
        var lo = 0, hi = rowStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if rowStarts[mid] <= row { lo = mid } else { hi = mid - 1 }
        }
        let k = row - rowStarts[lo]
        return (lo, k == 0 ? nil : k - 1)
    }

    func relativePath(ofResult k: Int) -> String {
        String(decoding: pathArena[(k == 0 ? 0 : pathEnds[k - 1])..<pathEnds[k]], as: UTF8.self)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { locate(row)?.match == nil }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let (k, m) = locate(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("row")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let t = NSTextField(labelWithString: "")
            t.lineBreakMode = .byTruncatingTail
            t.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(t)
            c.textField = t
            NSLayoutConstraint.activate([
                t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 8),
                t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -8),
                t.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        let r = results[k]
        if let m {
            cell.textField?.attributedStringValue = preview(row: row, result: k, match: m)
        } else {
            let n = r.ranges.count
            let s = NSMutableAttributedString(string: relativePath(ofResult: k),
                                              attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
            s.append(NSAttributedString(string: "   \(n)\(r.truncated ? "+" : "") match\(n == 1 ? "" : "es")" + (r.fromBuffer ? ", unsaved" : ""),
                                        attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            cell.textField?.attributedStringValue = s
        }
        return cell
    }

    /// "line: text" with the match in bold. Open documents: from the buffer now; files: read in the background.
    private func preview(row: Int, result k: Int, match m: Int) -> NSAttributedString {
        let r = results[k]
        if let p = previews[row] { return p }
        let line = r.lines[m] + 1
        let range = r.ranges[m]
        let rel = relativePath(ofResult: k)
        if let tree = bufferText?(rel) {
            // The buffer may have shrunk since the search: the match offset can be past its end.
            let p = Self.preview(line: line, range: range, readBytes: { lo, hi in
                lo <= tree.byteCount ? tree.copyBytes(lo..<min(hi, tree.byteCount)) : []
            })
            previews[row] = p
            return p
        }
        if !pendingPreviews.contains(row), let path = absolutePath?(rel) {
            pendingPreviews.insert(row)
            let gen = generation
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let p = Self.preview(line: line, range: range, readBytes: { lo, hi in Self.pread(path, lo, hi) })
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.generation == gen else { return }
                        self.pendingPreviews.remove(row)
                        if self.previews.count > 500 { self.previews.removeAll() }      // visible rows only
                        self.previews[row] = p
                        self.table.reloadData(forRowIndexes: [row], columnIndexes: [0])
                    }
                }
            }
        }
        return NSAttributedString(string: "\(line):", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                                                                   .foregroundColor: NSColor.secondaryLabelColor])
    }

    /// The line around `range` (at most ~120 bytes before the match and 200 after), match in bold.
    nonisolated static func preview(line: Int, range: Range<Int>, readBytes: (Int, Int) -> [UInt8]) -> NSAttributedString {
        let lo = max(0, range.lowerBound - 120)
        let hi = range.lowerBound + max(range.count, 1) + 200
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let bytes = readBytes(lo, hi)
        let at = range.lowerBound - lo
        guard at <= bytes.count else { return NSAttributedString(string: "\(line):") }
        var start = at
        while start > 0, bytes[start - 1] != 10, bytes[start - 1] != 13 { start -= 1 }
        while start < at, UTF8Util.isContinuation(bytes[start]) { start += 1 }
        let matchEnd = min(bytes.count, at + range.count)
        var end = matchEnd
        while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
        while end > matchEnd, end < bytes.count, UTF8Util.isContinuation(bytes[end]) { end -= 1 }
        let before = String(decoding: bytes[start..<at], as: UTF8.self)
        let match = String(decoding: bytes[at..<min(matchEnd, max(at, end))], as: UTF8.self)
        let after = String(decoding: bytes[min(matchEnd, end)..<end], as: UTF8.self)
        let s = NSMutableAttributedString(string: "\(line):  ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        let lead = before.drop { $0 == " " || $0 == "\t" }
        s.append(NSAttributedString(string: String(lead), attributes: [.font: font]))
        s.append(NSAttributedString(string: match, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                                                                 .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.35)]))
        s.append(NSAttributedString(string: after, attributes: [.font: font]))
        return s
    }

    nonisolated static func pread(_ path: String, _ lo: Int, _ hi: Int) -> [UInt8] {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var out = [UInt8](repeating: 0, count: max(0, hi - lo))
        let n = out.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, $0.count, off_t(lo)) }
        out.removeSubrange(max(0, n)...)
        return out
    }

    @objc private func rowClicked(_ sender: Any?) { openRow(table.clickedRow) }

    func openRow(_ row: Int) {
        guard let (k, m) = locate(row) else { return }
        let r = results[k]
        onOpenMatch?(relativePath(ofResult: k), r.ranges[m ?? 0])
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { openRow(table.selectedRow) } else { super.keyDown(with: event) }
    }
}
