import Testing
@testable import EditorCore

/// `|` marks the caret; `«` and `»` a selection (anchor at «).
private func buffer(_ s: String) -> EditBuffer {
    var bytes: [UInt8] = [], caret = 0, anchor: Int?, head: Int?
    for b in s.utf8 {
        switch b {
        case UInt8(ascii: "|"): caret = bytes.count
        case 0xC2: continue
        case 0xAB: anchor = bytes.count          // «
        case 0xBB: head = bytes.count            // »
        default: bytes.append(b)
        }
    }
    let buf = EditBuffer(tree: PieceTree(bytes))
    if let a = anchor, let h = head { buf.selection = Selection(anchor: a, head: h) } else { buf.setCaret(caret) }
    return buf
}

private func show(_ b: EditBuffer) -> String {
    var bytes = b.tree.copyBytes(0..<b.tree.byteCount)
    let s = b.selection
    if s.isEmpty {
        bytes.insert(UInt8(ascii: "|"), at: s.head)
    } else {
        bytes.insert(contentsOf: Array("»".utf8), at: s.range.upperBound)
        bytes.insert(contentsOf: Array("«".utf8), at: s.range.lowerBound)
    }
    return String(decoding: bytes, as: UTF8.self)
}

private let nl: [UInt8] = [10]

@Suite struct MarkdownLinePrefixTests {
    @Test func parsesItems() {
        let p = MarkdownLinePrefix(Array("  - [x] done".utf8))
        #expect(p.indentWidth == 2 && p.marker == .bullet(45) && p.task == 4..<8 && p.checked && p.contentStart == 8)
        let o = MarkdownLinePrefix(Array("> 12) text".utf8))
        #expect(o.quoteEnd == 2 && o.marker == .ordered(12, digits: 2..<4, delimiter: 41) && o.contentStart == 6)
        #expect(MarkdownLinePrefix(Array("* * *".utf8)).marker == nil)
        #expect(MarkdownLinePrefix(Array("---".utf8)).marker == nil)
        #expect(MarkdownLinePrefix(Array("-x".utf8)).marker == nil)
        #expect(MarkdownLinePrefix(Array("1.5 apples".utf8)).marker == nil)
        #expect(MarkdownLinePrefix(Array("-".utf8)).marker == .bullet(45))
        #expect(MarkdownLinePrefix(Array("\t- a".utf8)).indentWidth == 4)
    }
}

@Suite struct MarkdownEditingTests {
    func newline(_ s: String) -> String? {
        let b = buffer(s)
        return b.markdownNewline(nl) ? show(b) : nil
    }

    @Test func continuesLists() {
        #expect(newline("- one|") == "- one\n- |")
        #expect(newline("  * one|\n") == "  * one\n  * |\n")
        #expect(newline("- [x] done|") == "- [x] done\n- [ ] |")
        #expect(newline("9. nine|") == "9. nine\n10. |")
        #expect(newline("1) a|") == "1) a\n2) |")
        #expect(newline("> quoted|") == "> quoted\n> |")
        #expect(newline("> - in quote|") == "> - in quote\n> - |")
        #expect(newline("- spl|it") == "- spl\n- |it")
        #expect(newline("plain|") == nil)
        #expect(newline("|- item") == nil)                 // caret before the marker
    }

    @Test func emptyItemEndsList() {
        #expect(newline("- a\n- |") == "- a\n|")
        #expect(newline("- a\n- [ ] |") == "- a\n|")
        #expect(newline("> a\n> |") == "> a\n|")
        #expect(newline("> - a\n> - |") == "> - a\n> |")
        // A nested empty item moves out one level.
        #expect(newline("- a\n  - |") == "- a\n- |")
    }

    @Test func renumbersBelow() {
        #expect(newline("1. a|\n2. b\n3. c\n\nafter") == "1. a\n2. |\n3. b\n4. c\n\nafter")
        #expect(newline("1. a|\n   text\n2. b\n   1. x\n3. c") == "1. a\n2. |\n   text\n3. b\n   1. x\n4. c")
        // "1. 1. 1." lists stay that way.
        #expect(newline("1. a\n1. b|\n1. c") == "1. a\n1. b\n1. |\n1. c")
        #expect(newline("1. a|\n1. b\n1. c") == "1. a\n1. |\n1. b\n1. c")
        // Another list after a paragraph is left alone.
        #expect(newline("1. a|\n\npara\n\n1. x") == "1. a\n2. |\n\npara\n\n1. x")
    }

    @Test func undoIsOneStep() {
        let b = buffer("1. a|\n2. b")
        #expect(b.markdownNewline(nl))
        #expect(show(b) == "1. a\n2. |\n3. b")
        #expect(b.undo())
        #expect(show(b) == "1. a|\n2. b")
    }

    @Test func crlfDocuments() {
        let b = buffer("- a|\r\n- b")
        #expect(b.markdownNewline([13, 10]))
        #expect(show(b) == "- a\r\n- |\r\n- b")
    }

    func indent(_ s: String, outdent: Bool = false) -> String? {
        let b = buffer(s)
        return b.markdownIndent(outdent: outdent) ? show(b) : nil
    }

    @Test func indentsUnderPreviousItem() {
        #expect(indent("- a\n- b|") == "- a\n  - b|")
        #expect(indent("1. a\n2. b|\n3. c") == "1. a\n   1. b|\n2. c")
        #expect(indent("- a\n  - b\n  - c|") == "- a\n  - b\n    - c|")
        #expect(indent("plain|") == nil)
    }

    @Test func outdents() {
        #expect(indent("- a\n  - b|", outdent: true) == "- a\n- b|")
        #expect(indent("1. a\n   1. b|\n2. c", outdent: true) == "1. a\n2. b|\n3. c")
        #expect(indent("- a|", outdent: true) == "- a|")       // already out: consumed, no change
    }

    @Test func indentsSelectedItems() {
        let b = buffer("- a\n«- b\n- c»\n- d")
        #expect(b.markdownIndent(outdent: false))
        #expect(show(b) == "- a\n«  - b\n  - c»\n- d")
        #expect(b.undo())
        #expect(show(b) == "- a\n«- b\n- c»\n- d")
    }

    func wrap(_ s: String, _ k: EditBuffer.MarkdownWrap) -> String {
        let b = buffer(s)
        #expect(b.toggleMarkdownWrap(k))
        return show(b)
    }

    @Test func togglesEmphasis() {
        #expect(wrap("a «word» b", .bold) == "a **«word»** b")
        #expect(wrap("a **«word»** b", .bold) == "a «word» b")
        #expect(wrap("a «**word**» b", .bold) == "a «word» b")
        #expect(wrap("a «word» b", .italic) == "a _«word»_ b")
        #expect(wrap("a *«word»* b", .italic) == "a «word» b")
        #expect(wrap("a **«word»** b", .italic) == "a **_«word»_** b")    // bold markers are not italic
        #expect(wrap("a ***«word»*** b", .italic) == "a **«word»** b")
        #expect(wrap("x|", .code) == "x`|`")
        #expect(wrap("x`|`", .code) == "x|")
        #expect(wrap("«a» b", .code) == "`«a»` b")
    }

    @Test func togglesAtEveryCursor() {
        let b = buffer("one two")
        b.setSelections([Selection(anchor: 0, head: 3), Selection(anchor: 4, head: 7)], primary: 1)
        #expect(b.toggleMarkdownWrap(.bold))
        #expect(String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) == "**one** **two**")
        #expect(b.selections.all == [Selection(anchor: 2, head: 5), Selection(anchor: 10, head: 13)])
        #expect(b.selections.primary == 1)
    }

    @Test func overlappingMarkersAreNotApplied() {
        // `a` and `b` both claim the middle `*`: unwrapping both would merge the edits and drop text.
        let b = buffer("*a*b*")
        b.setSelections([Selection(anchor: 1, head: 2), Selection(anchor: 3, head: 4)], primary: 0)
        #expect(!b.toggleMarkdownWrap(.italic))
        #expect(String(decoding: b.tree.copyBytes(0..<b.tree.byteCount), as: UTF8.self) == "*a*b*")
    }

    @Test func links() {
        let b = buffer("see «docs» here")
        #expect(b.toggleMarkdownLink())
        #expect(show(b) == "see [docs](|) here")
        let u = buffer("«https://example.com»")
        #expect(u.toggleMarkdownLink())
        #expect(show(u) == "[|](https://example.com)")
        let off = buffer("«[docs](https://x.y)»")
        #expect(off.toggleMarkdownLink())
        #expect(show(off) == "«docs»")
        let e = buffer("|")
        #expect(e.toggleMarkdownLink())
        #expect(show(e) == "[|]()")
    }

    @Test func pasteURLMakesLink() {
        let b = buffer("see «docs» here")
        #expect(b.pasteMarkdownLink(Array("https://example.com/a?b=c".utf8)))
        #expect(show(b) == "see [docs](https://example.com/a?b=c)| here")
        #expect(!buffer("see «docs» here").pasteMarkdownLink(Array("not a url".utf8)))
        #expect(!buffer("see |docs here").pasteMarkdownLink(Array("https://example.com".utf8)))
        #expect(!buffer("«two\nlines»").pasteMarkdownLink(Array("https://example.com".utf8)))
        #expect(EditBuffer.isURL(Array("HTTPS://X.Y".utf8)))
        #expect(!EditBuffer.isURL(Array("https://".utf8)))
    }

    func heading(_ s: String, _ d: Int) -> String {
        let b = buffer(s)
        #expect(b.changeMarkdownHeadingLevel(by: d))
        return show(b)
    }

    @Test func headingLevels() {
        #expect(heading("Title|", 1) == "# Title|")
        #expect(heading("|Title", 1) == "# |Title")
        #expect(heading("# Title|", 1) == "## Title|")
        #expect(heading("###### Title|", 1) == "###### Title|")
        #expect(heading("## Title|", -1) == "# Title|")
        #expect(heading("# Title|", -1) == "Title|")
        #expect(heading("Title|", -1) == "Title|")
        #expect(heading("#hashtag|", 1) == "# #hashtag|")
        #expect(heading("«a\nb»", 1) == "«# a\n# b»")
    }

    func checkbox(_ s: String) -> String {
        let b = buffer(s)
        #expect(b.toggleMarkdownCheckbox())
        return show(b)
    }

    @Test func checkboxes() {
        #expect(checkbox("- [ ] task|") == "- [x] task|")
        #expect(checkbox("- [x] task|") == "- [ ] task|")
        #expect(checkbox("- task|") == "- [ ] task|")
        #expect(checkbox("1. task|") == "1. [ ] task|")
        #expect(checkbox("  task|") == "  - [ ] task|")
        #expect(checkbox("«- [ ] a\n- [x] b»") == "«- [x] a\n- [ ] b»")
    }

    @Test func boundedInLargeDocuments() {
        // A list of 100k items: Return near the top renumbers at most the scan window.
        var text = ""
        for i in 1...100_000 { text += "\(i). item\n" }
        let b = EditBuffer(tree: PieceTree(Array(text.utf8)))
        b.setCaret(7)       // end of "1. item"
        #expect(b.markdownNewline(nl))
        let head = String(decoding: b.tree.copyBytes(0..<30), as: UTF8.self)
        #expect(head.hasPrefix("1. item\n2. \n3. item\n4. item"))
    }
}
