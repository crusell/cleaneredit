import AppKit
import EditorCore
import WebKit
import XCTest
@testable import CleanerEdit

/// Phase 7: Markdown editing aids through the editor view and menus, and the preview pane (rendering, block
/// updates, scroll sync, local images from the folder, JavaScript off, remote loads blocked, size limit, teardown).
@MainActor
final class MarkdownTests: XCTestCase {
    var dir: URL!
    var folderURL: URL { dir.appendingPathComponent("notes") }
    var windows: [MainWindowController] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folderURL.appendingPathComponent("img"), withIntermediateDirectories: true)
        // 2x1 PNG.
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: folderURL.appendingPathComponent("img/pic.png"))
        try png.write(to: dir.appendingPathComponent("outside.png"))
        MarkdownPreview.protection = [.contentRules, .csp]
    }

    override func tearDown() async throws {
        for wc in windows {
            wc.closePreview()
            for t in wc.tabs { t.close() }
            wc.closeFolder(nil)
            wc.window?.orderOut(nil)
        }
        windows.removeAll()
        MarkdownPreview.protection = [.contentRules, .csp]
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    func wait(_ timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return true
    }

    func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    func text(_ v: EditorView) -> String { String(decoding: v.tree.copyBytes(0..<v.tree.byteCount), as: UTF8.self) }

    // MARK: Editing aids in the view

    func makeView(_ text: String, syntax: SyntaxLanguage? = .markdown) throws -> EditorView {
        let doc = Document()
        doc.buffer.replace(0..<0, with: Array(text.utf8))
        doc.buffer.setCaret(text.utf8.count)
        doc.syntaxOverride = .some(syntax)
        let view = try XCTUnwrap(EditorView(document: doc))
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        return view
    }

    func testReturnContinuesListsOnlyInMarkdown() throws {
        let v = try makeView("- [x] one")
        v.insertNewline(nil)
        v.insertText("two", replacementRange: NSRange(location: NSNotFound, length: 0))
        v.insertNewline(nil)
        XCTAssertEqual(text(v), "- [x] one\n- [ ] two\n- [ ] ")
        v.insertNewline(nil)                                    // empty item ends the list
        XCTAssertEqual(text(v), "- [x] one\n- [ ] two\n")
        let plain = try makeView("- one", syntax: nil)
        plain.insertNewline(nil)
        XCTAssertEqual(text(plain), "- one\n")
    }

    func testTabIndentsAndRenumbers() throws {
        let v = try makeView("1. a\n2. b\n3. c")
        v.buffer.setCaret(9)                                    // in "2. b"
        v.insertTab(nil)
        XCTAssertEqual(text(v), "1. a\n   1. b\n2. c")
        v.insertBacktab(nil)
        XCTAssertEqual(text(v), "1. a\n2. b\n3. c")
        XCTAssertTrue(v.document.undo())
        XCTAssertEqual(text(v), "1. a\n   1. b\n2. c")
        let p = try makeView("text")
        p.insertTab(nil)
        XCTAssertEqual(text(p), "text\t")
    }

    func testFormatCommandsAndValidation() throws {
        let v = try makeView("make this bold")
        v.buffer.selection = Selection(anchor: 10, head: 14)
        v.toggleBold(nil)
        XCTAssertEqual(text(v), "make this **bold**")
        v.toggleBold(nil)
        XCTAssertEqual(text(v), "make this bold")
        v.buffer.setCaret(0)
        v.increaseHeadingLevel(nil)
        v.toggleCheckbox(nil)
        XCTAssertEqual(text(v), "- [ ] # make this bold")
        let item = NSMenuItem(title: "Bold", action: #selector(EditorView.toggleBold(_:)), keyEquivalent: "")
        XCTAssertTrue(v.validateMenuItem(item))
        let plain = try makeView("x", syntax: .swift)
        XCTAssertFalse(plain.validateMenuItem(item))
    }

    func testPasteURLOverSelectionMakesLink() throws {
        let v = try makeView("read the docs")
        v.buffer.selection = Selection(anchor: 9, head: 13)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("https://example.com/docs\n", forType: .string)
        v.paste(nil)
        XCTAssertEqual(text(v), "read the [docs](https://example.com/docs)")
        // Not over a selection: a plain paste.
        v.paste(nil)
        XCTAssertEqual(text(v), "read the [docs](https://example.com/docs)https://example.com/docs\n")
    }

    // MARK: Preview

    func write(_ rel: String, _ text: String) throws -> URL {
        let url = folderURL.appendingPathComponent(rel)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// A window with the notes folder open, `file` active and the preview shown and rendered.
    func previewWindow(_ file: URL, folder: Bool = true) throws -> (MainWindowController, MarkdownPreview) {
        let wc = try XCTUnwrap(MainWindowController.make())
        windows.append(wc)
        if folder { wc.openFolder(folderURL) }
        wc.open([file])
        wc.window?.setContentSize(NSSize(width: 1000, height: 600))
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNil(wc.preview)
        wc.toggleMarkdownPreview(nil)
        let p = try XCTUnwrap(wc.preview)
        XCTAssertTrue(wait { p.renderCount > 0 && self.pageReady(p) }, "preview did not render")
        return (wc, p)
    }

    func pageReady(_ p: MarkdownPreview) -> Bool { p.webView != nil && !(p.webView!.isLoading) && p.renderedVersion >= 0 }

    /// Runs `js` (a function body) in a test content world and returns its result.
    func js(_ p: MarkdownPreview, _ body: String) throws -> Any? {
        var result: Result<Any, Error>?
        p.webView?.callAsyncJavaScript(body, arguments: [:], in: nil, in: .defaultClient) { result = $0 }
        XCTAssertTrue(wait { result != nil })
        switch result {
        case .success(let v)?: return v
        case .failure(let e)?: throw e
        case nil: return nil
        }
    }

    func testPreviewRendersAndPatchesChangedBlocks() throws {
        let url = try write("doc.md", "# Title\n\nFirst paragraph.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] task\n")
        let (wc, p) = try previewWindow(url)
        XCTAssertEqual(try js(p, "return document.querySelector('h1').textContent") as? String, "Title")
        XCTAssertEqual(try js(p, "return document.querySelectorAll('td').length") as? Int, 2)
        XCTAssertEqual(try js(p, "return document.getElementById('ce').children.length") as? Int, 4)
        // Mark the heading's block; an edit further down must leave it in place.
        _ = try js(p, "document.getElementById('ce').children[0].setAttribute('data-keep', '1'); return 0")
        let doc = try XCTUnwrap(wc.activeDocument)
        let at = "# Title\n\nFirst paragraph".utf8.count
        wc.editorView.buffer.setCaret(at)
        wc.editorView.insertText(" edited\n\nNew", replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = p.renderCount
        XCTAssertTrue(wait { p.renderCount > before && p.renderedVersion == doc.buffer.version })
        pump(0.1)
        XCTAssertEqual(try js(p, "return document.getElementById('ce').children[0].getAttribute('data-keep')") as? String, "1")
        XCTAssertEqual(try js(p, "return document.querySelectorAll('p')[0].textContent") as? String, "First paragraph edited")
        XCTAssertEqual(try js(p, "return document.querySelectorAll('p')[1].textContent") as? String, "New.")
        // Line tags below the edit moved down by two lines.
        XCTAssertEqual(try js(p, "return document.querySelector('table').parentElement.dataset.s") as? String, "7")
        XCTAssertEqual(p.blocks.count, 5)
    }

    func testDebounce() throws {
        let url = try write("doc.md", "text\n")
        let (wc, p) = try previewWindow(url)
        let before = p.renderCount
        for _ in 0..<10 {
            wc.editorView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.02)
        }
        XCTAssertEqual(p.renderCount, before, "rendered within 100 ms of typing")
        XCTAssertTrue(wait { p.renderCount > before })
        pump(0.3)
        XCTAssertEqual(p.renderCount, before + 1)
    }

    func testPageJavaScriptIsOff() throws {
        let url = try write("doc.md", "# T\n\n<img src=\"x.png\" onerror=\"document.title='ran'\">\n\n<script>document.title='ran'</script>\n")
        let (_, p) = try previewWindow(url)
        pump(0.5)
        XCTAssertNotEqual(try js(p, "return document.title") as? String, "ran")
        XCTAssertEqual(try js(p, "return document.querySelectorAll('script').length") as? Int, 0)    // tag filter
    }

    func testRawHTMLCannotNavigateThePage() throws {
        let url = try write("doc.md", "# T\n\n<meta http-equiv=\"refresh\" content=\"0;url=img/pic.png\">\n\ntext\n")
        let (_, p) = try previewWindow(url)
        pump(1)
        XCTAssertEqual(try js(p, "return document.getElementById('ce') ? 1 : 0") as? Int, 1)
    }

    func testFootnoteLinksScrollThePage() throws {
        var md = "Note[^1].\n\n"
        for i in 1...100 { md += "Paragraph \(i).\n\n" }
        let url = try write("doc.md", md + "[^1]: The note.\n")
        let (_, p) = try previewWindow(url)
        let top = try XCTUnwrap(try js(p, "return window.scrollY") as? Double)
        _ = try js(p, "document.querySelector('a[data-footnote-ref]').click(); return 0")
        XCTAssertTrue(wait(3) { ((try? self.js(p, "return window.scrollY")) as? Double ?? 0) > top + 500 },
                      "footnote link did not scroll")
        XCTAssertEqual(try js(p, "return document.getElementById('ce') ? 1 : 0") as? Int, 1)
    }

    func testLocalImagesOnlyFromTheOpenFolder() throws {
        let url = try write("doc.md", "![in](img/pic.png)\n\n![out](../../outside.png)\n\n![abs](\(dir.path)/outside.png)\n")
        let (_, p) = try previewWindow(url)
        let loaded = "return Array.from(document.images).map(i => i.complete && i.naturalWidth > 0)"
        XCTAssertTrue(wait { ((try? self.js(p, loaded)) as? [Bool])?.first == true })
        XCTAssertEqual(try js(p, loaded) as? [Bool], [true, false, false])
        XCTAssertEqual(try js(p, "return document.images[0].naturalWidth") as? Int, 2)
    }

    func testNoImagesWithoutFolder() throws {
        let url = try write("doc.md", "![in](img/pic.png)\n")
        let (_, p) = try previewWindow(url, folder: false)
        pump(0.5)
        XCTAssertEqual(try js(p, "return document.images[0].naturalWidth") as? Int, 0)
    }

    // MARK: Remote loads

    /// The loopback probe started by scripts/test.sh (scripts/tools/fetch_probe.py): counts requests it gets.
    func probe() throws -> Int {
        guard let port = ProcessInfo.processInfo.environment["CE_FETCH_PROBE_PORT"] else {
            throw XCTSkip("no fetch probe (run scripts/test.sh)")
        }
        return Int(port)!
    }

    func probeCount(_ port: Int, reset: Bool = false) throws -> Int {
        let url = URL(string: "http://127.0.0.1:\(port)/\(reset ? "reset" : "count")")!
        var out: Data?
        URLSession.shared.dataTask(with: url) { d, _, _ in out = d ?? Data() }.resume()
        XCTAssertTrue(wait { out != nil })
        let json = try JSONSerialization.jsonObject(with: out ?? Data()) as? [String: Any]
        return json?["count"] as? Int ?? 0
    }

    func remoteFetches(_ protection: MarkdownPreview.Protection) throws -> Int {
        let port = try probe()
        _ = try probeCount(port, reset: true)
        MarkdownPreview.protection = protection
        let md = """
        ![md](http://127.0.0.1:\(port)/markdown.png)

        <img src="http://127.0.0.1:\(port)/raw.png">

        <div style="background:url(http://127.0.0.1:\(port)/css.png);width:10px;height:10px"></div>

        <link rel="stylesheet" href="http://127.0.0.1:\(port)/style.css">
        """
        let url = try write("remote-\(protection.rawValue).md", md)
        let (_, p) = try previewWindow(url)
        pump(1.5)
        p.tearDown()
        return try probeCount(port)
    }

    func testRemoteImageIsNotFetched() throws {
        XCTAssertEqual(try remoteFetches([.contentRules, .csp]), 0)
    }

    func testContentRuleListAloneBlocksRemoteLoads() throws {
        XCTAssertEqual(try remoteFetches([.contentRules]), 0)
    }

    /// Control: without the blocking layers the same page does fetch, so the probe sees loads.
    func testProbeSeesFetchesWithoutBlocking() throws {
        XCTAssertGreaterThan(try remoteFetches([]), 0)
    }

    // MARK: Lifecycle

    func testPreviewIsLazyAndTornDown() throws {
        let url = try write("doc.md", "# A\n")
        let wc = try XCTUnwrap(MainWindowController.make())
        windows.append(wc)
        wc.open([url])
        XCTAssertNil(wc.preview)
        XCTAssertFalse(wc.window?.contentView?.subviews.contains { $0 is MarkdownPreview } ?? true)
        // WebKit autoreleases the new view: drain as the app's run loop would after the menu command.
        autoreleasepool { wc.toggleMarkdownPreview(nil) }
        let p = try XCTUnwrap(wc.preview)
        XCTAssertTrue(wait { p.renderCount > 0 })
        weak var web: WKWebView?
        autoreleasepool { web = p.webView }
        XCTAssertNotNil(web)
        autoreleasepool { wc.toggleMarkdownPreview(nil) }
        XCTAssertNil(wc.preview)
        XCTAssertNil(p.webView)
        XCTAssertTrue(wait { web == nil }, "web view still alive after closing the preview")
    }

    func testPreviewOffAboveSizeLimitAndForOtherSyntaxes() throws {
        var big = "# Big\n\n"
        let line = String(repeating: "word ", count: 20) + "\n"
        while big.utf8.count <= MarkdownPreview.sizeLimit { big += line }
        let bigURL = try write("big.md", big)
        let swiftURL = try write("code.swift", "let x = 1\n")
        let smallURL = try write("small.md", "# Small\n")
        let (wc, p) = try previewWindow(smallURL)
        wc.open([bigURL])
        XCTAssertTrue(wait { wc.activeDocument?.loadProgress == nil && wc.activeDocument?.url == bigURL })
        wc.updatePreview()
        XCTAssertTrue(p.webView?.isHidden ?? true)
        wc.open([swiftURL])
        XCTAssertTrue(p.webView?.isHidden ?? true)
        wc.open([smallURL])
        XCTAssertEqual(p.webView?.isHidden, false)
        XCTAssertTrue(wait { (try? self.js(p, "return document.querySelector('h1').textContent") as? String) == "Small" })
    }

    func testScrollSyncBothWays() throws {
        var md = ""
        for i in 1...200 { md += "## Heading \(i)\n\nParagraph \(i).\n\n" }
        let url = try write("long.md", md)
        let (wc, p) = try previewWindow(url)
        // Scroll events are dispatched when the page renders: the window has to be on screen.
        wc.window?.orderFrontRegardless()
        // Editor to preview: line 401 is "## Heading 101".
        wc.editorView.scrollTo(offset: wc.editorView.tree.lineStart(400))
        let target = "return document.querySelectorAll('h2')[100].getBoundingClientRect().top"
        XCTAssertTrue(wait { ((try? self.js(p, target)) as? Double).map { abs($0) < 40 } ?? false }, "preview did not follow")
        // Preview to editor.
        var got: Double?
        p.onScroll = { got = $0; wc.previewScrolled(toLine: $0) }
        _ = try js(p, "document.querySelectorAll('h2')[150].scrollIntoView(); return 0")
        XCTAssertTrue(wait { got != nil })
        let top = try XCTUnwrap(wc.editorTopLine)
        XCTAssertEqual(top, 601, accuracy: 3)      // "## Heading 151"
    }
}
