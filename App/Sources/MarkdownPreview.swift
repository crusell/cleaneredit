import AppKit
import EditorCore
import MarkdownCore
import UniformTypeIdentifiers
import WebKit

/// Markdown preview pane (PLAN 6): a `WKWebView` created on first show and torn down when the pane closes
/// (PLAN 3.12: it costs tens of MB in WebKit's processes).
///
/// - Rendering: cmark-gfm (`MarkdownRenderer`) on a background queue, 100 ms after the last change. Each top-level
///   block is a `<div>` tagged with its source lines; an update replaces only the blocks that changed
///   (`MarkdownBlockDiff`) and shifts the line tags of those below.
/// - Page JavaScript is off. The app's own script (block updates, scroll sync) runs in a separate content world.
/// - Remote loads are blocked by a content rule list (and a Content-Security-Policy as a second layer). Local
///   images are served by a `ce-file:` scheme handler, only from inside the window's open folder (PLAN 3.11).
/// - Off above 5 MB.
@MainActor
final class MarkdownPreview: NSView, WKNavigationDelegate {
    static let sizeLimit = 5 << 20
    static let debounce: TimeInterval = 0.1
    static let scheme = "ce-file"
    private static let tooLargeMessage = "The preview is off for documents over 5 MB."
    private static let unavailableMessage = "The preview is unavailable (its content blocker failed to load)."

    /// The blocking layers, for tests that prove each one stops a remote load (and that without them it happens).
    struct Protection: OptionSet {
        let rawValue: Int
        static let contentRules = Protection(rawValue: 1)
        static let csp = Protection(rawValue: 2)
    }
    static var protection: Protection = [.contentRules, .csp]

    private(set) var webView: WKWebView?
    private let message = NSTextField(wrappingLabelWithString: "")
    private let assets = AssetSchemeHandler()
    private(set) weak var document: Document?
    /// Blocks shown in the page, and the buffer version they were rendered from.
    private(set) var blocks: [MarkdownBlock] = []
    private(set) var renderedVersion = -1
    private weak var renderedDocument: Document?
    /// The URL the page was loaded at: the only main-frame navigation allowed (and links within it).
    private var pageURL: URL?
    private var pageLoaded = false
    private var pending: DispatchWorkItem?
    private var generation = 0
    private var rendering = false
    private var lastLine: Double?
    private var scrollSendScheduled = false
    private var rulesFailed = false
    private static let world = WKContentWorld.world(name: "CleanerEdit")
    private static let queue = DispatchQueue(label: "org.cleaneredit.markdown", qos: .userInitiated)
    nonisolated(unsafe) private static var ruleList: WKContentRuleList?

    /// The page scrolled (by the user): the source line now at its top.
    var onScroll: ((Double) -> Void)?
    /// Tests and measurements: a render was applied to the page (full load or block update).
    var onUpdate: (() -> Void)?
    /// Time the last render took in the background, and the main-thread time of handing it to the page (ms).
    private(set) var lastRenderMs: Double = 0
    private(set) var lastHandOffMs: Double = 0
    private(set) var renderCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.isHidden = true
        addSubview(message)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        webView?.frame = bounds
        let h: CGFloat = 60
        message.frame = NSRect(x: 16, y: (bounds.height - h) / 2, width: max(0, bounds.width - 32), height: h)
    }

    // MARK: Showing a document

    /// Shows `doc` (nil: nothing), with local images allowed under `folder` (a real path).
    func show(_ doc: Document?, folder: String?) {
        if assets.root != folder {
            assets.root = folder
            pageLoaded = false              // reload: images may resolve now (or no longer)
        }
        document = doc
        guard let doc, doc.syntax == .markdown else {
            return showMessage(doc == nil ? "" : "The preview shows Markdown documents.")
        }
        guard doc.tree.byteCount <= Self.sizeLimit else {
            return showMessage(Self.tooLargeMessage)
        }
        message.isHidden = true
        if webView == nil { makeWebView() }
        webView?.isHidden = false
        if renderedDocument !== doc {
            renderedDocument = doc
            resetPage()
            lastLine = nil
        }
        textChanged(immediately: true)
    }

    /// Forgets what the page shows: the next render loads it from scratch.
    private func resetPage() {
        renderedVersion = -1
        blocks = []
        pageLoaded = false
    }

    private func showMessage(_ text: String) {
        pending?.cancel()
        message.stringValue = text
        message.isHidden = text.isEmpty
        webView?.isHidden = true
    }

    /// The document's text changed: render after the debounce.
    func textChanged(immediately: Bool = false) {
        guard let doc = document, doc.syntax == .markdown else { return }
        if doc.tree.byteCount > Self.sizeLimit { return showMessage(Self.tooLargeMessage) }
        // Shown while over the limit, and now under it: set the page up for it.
        if webView == nil || renderedDocument !== doc { return show(doc, folder: assets.root) }
        // Without the content rules nothing renders: keep saying so.
        if rulesFailed { return showMessage(Self.unavailableMessage) }
        if !message.isHidden { message.isHidden = true; webView?.isHidden = false }
        guard doc.buffer.version != renderedVersion || !pageLoaded else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.render() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediately ? 0 : Self.debounce), execute: work)
    }

    /// Renders the current text in the background, then patches (or loads) the page.
    private func render() {
        guard let doc = document, let webView, Self.ruleList != nil || !Self.protection.contains(.contentRules) else { return }
        guard !rendering else { return textChanged() }       // one at a time; the next starts when this lands
        generation += 1
        let gen = generation, tree = doc.tree, version = doc.buffer.version, old = pageLoaded ? blocks : []
        rendering = true
        Self.queue.async { [weak self] in
            let start = Perf.now()
            let bytes = tree.copyBytes(0..<tree.byteCount)
            let new = MarkdownRenderer.blocks(bytes)
            let diff = old.isEmpty ? nil : MarkdownBlockDiff(old: old, new: new)
            let ms = Perf.ms(Perf.now() - start)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.rendering = false
                    guard gen == self.generation, doc === self.document, self.webView === webView else { return }
                    let t0 = Perf.now()
                    defer { self.lastHandOffMs = Perf.ms(Perf.now() - t0) }
                    self.lastRenderMs = ms
                    self.renderCount += 1
                    self.blocks = new
                    self.renderedVersion = version
                    if let diff, self.pageLoaded {
                        self.apply(diff)
                    } else {
                        self.load(new, doc)
                    }
                    if doc.buffer.version != version { self.textChanged() }
                }
            }
        }
    }

    private func load(_ blocks: [MarkdownBlock], _ doc: Document) {
        pageLoaded = false
        let base = doc.url.map { Self.assetURL($0.deletingLastPathComponent().resolvingSymlinksInPath().path + "/") }
        let url = base ?? URL(string: "\(Self.scheme):///")!
        pageURL = url
        webView?.loadHTMLString(Self.page(blocks), baseURL: url)
    }

    private func apply(_ diff: MarkdownBlockDiff) {
        guard !diff.isEmpty else { onUpdate?(); return }
        let args: [String: Any] = [
            "start": diff.start, "removed": diff.removed,
            "html": diff.inserted.map(\.html),
            "lines": diff.inserted.map { b in b.lines.map { [$0.lowerBound, $0.upperBound] } ?? [0, 0] },
            "delta": diff.lineDelta,
        ]
        webView?.callAsyncJavaScript("ceApply(start, removed, html, lines, delta)", arguments: args, in: nil,
                                     in: Self.world) { [weak self] _ in
            guard let self else { return }
            if let l = self.lastLine { self.sendScroll(l) }
            self.onUpdate?()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if let l = lastLine { sendScroll(l) }
        onUpdate?()
        if let doc = document, doc.buffer.version != renderedVersion { textChanged() }
    }

    /// Only our own page loads (raw HTML in it, such as a meta refresh, cannot load another file of the folder),
    /// and links within it (footnotes) work; links to the web open in the browser, everything else is refused.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == true, let url = action.request.url, let page = pageURL,
           url.scheme == Self.scheme, url.path == page.path,
           action.navigationType == .other || (action.navigationType == .linkActivated && url.fragment != nil) {
            return decisionHandler(.allow)
        }
        if action.navigationType == .linkActivated, let url = action.request.url,
           ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Reload from scratch (the content process crashed or was killed under memory pressure).
        resetPage()
        textChanged(immediately: true)
    }

    // MARK: Scroll sync

    /// The editor's top line (1-based, fractional) changed: scroll the page to match.
    func editorScrolled(toLine line: Double) {
        guard line != lastLine else { return }
        lastLine = line
        guard !scrollSendScheduled else { return }
        scrollSendScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scrollSendScheduled = false
                if let l = self.lastLine { self.sendScroll(l) }
            }
        }
    }

    private func sendScroll(_ line: Double) {
        guard pageLoaded, let webView, !webView.isHidden else { return }
        webView.callAsyncJavaScript("ceScrollTo(line)", arguments: ["line": line], in: nil, in: Self.world, completionHandler: nil)
    }

    fileprivate func pageScrolled(_ line: Double) {
        lastLine = line
        onScroll?(line)
    }

    // MARK: Setup and teardown

    private func makeWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.isElementFullscreenEnabled = false
        config.setURLSchemeHandler(assets, forURLScheme: Self.scheme)
        config.mediaTypesRequiringUserActionForPlayback = .all
        let content = config.userContentController
        content.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                                           in: Self.world))
        content.add(ScriptHandler(self), contentWorld: Self.world, name: "ce")
        if Self.protection.contains(.contentRules), let list = Self.ruleList { content.add(list) }
        let web = WKWebView(frame: bounds, configuration: config)
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = false
        web.allowsMagnification = true
        web.setAccessibilityLabel("Markdown Preview")
        addSubview(web, positioned: .below, relativeTo: message)
        webView = web
        if Self.protection.contains(.contentRules) && Self.ruleList == nil { compileRules(then: web) }
    }

    /// Compiles (first time) or looks up the content rule list, then adds it and renders.
    private func compileRules(then web: WKWebView) {
        let store = WKContentRuleListStore.default()!
        let id = "CleanerEditBlockRemote-1"
        let finish: @MainActor (WKContentRuleList?) -> Void = { [weak self, weak web] list in
            // Without the rules nothing is shown: remote loads must stay blocked.
            guard let list else {
                self?.rulesFailed = true
                self?.showMessage(Self.unavailableMessage)
                return
            }
            Self.ruleList = list
            guard let self, let web, self.webView === web else { return }
            web.configuration.userContentController.add(list)
            self.textChanged(immediately: true)
        }
        store.lookUpContentRuleList(forIdentifier: id) { list, _ in
            if let list { return finish(list) }
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: Self.rules) { list, error in
                if let error { NSLog("Markdown preview: content rules failed: \(error)") }
                finish(list)
            }
        }
    }

    /// Releases the web view (and with it WebKit's content process).
    func tearDown() {
        pending?.cancel()
        pending = nil
        generation += 1
        rendering = false
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.removeFromSuperview()
        webView = nil
        document = nil
        renderedDocument = nil
        pageURL = nil
        resetPage()
        lastLine = nil
    }

    // MARK: Page

    static func assetURL(_ path: String) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = ""
        c.path = path
        return c.url!
    }

    /// Blocks everything, then lets our scheme, `data:` and `about:` through.
    static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ce-file:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
    """

    static func page(_ blocks: [MarkdownBlock]) -> String {
        var s = "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        if protection.contains(.csp) {
            s += "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src ce-file: data:; "
            s += "media-src ce-file: data:; style-src 'unsafe-inline'; font-src ce-file: data:\">"
        }
        s += "<meta name=\"color-scheme\" content=\"light dark\"><style>\(css)</style></head><body><article id=\"ce\">"
        for b in blocks { s += blockHTML(b) }
        return s + "</article></body></html>"
    }

    static func blockHTML(_ b: MarkdownBlock) -> String {
        if let l = b.lines { return "<div class=\"b\" data-s=\"\(l.lowerBound)\" data-e=\"\(l.upperBound)\">\(b.html)</div>" }
        return "<div class=\"b\">\(b.html)</div>"
    }

    /// The app's script (its own content world): block updates and scroll sync. Page JavaScript stays off.
    static let script = """
    (() => {
      const root = () => document.getElementById('ce');
      // Scroll position the app last set: a scroll event that ends there is our own, not the user's.
      let ownY = -1, ticking = false;
      window.ceApply = (start, removed, html, lines, delta) => {
        const r = root(), kids = r.children;
        for (let i = 0; i < removed && start < kids.length; i++) kids[start].remove();
        const ref = kids[start] || null, frag = document.createDocumentFragment();
        for (let i = 0; i < html.length; i++) {
          const d = document.createElement('div');
          d.className = 'b';
          if (lines[i][0] > 0) { d.dataset.s = lines[i][0]; d.dataset.e = lines[i][1]; }
          d.innerHTML = html[i];
          frag.append(d);
        }
        r.insertBefore(frag, ref);
        if (delta) {
          for (let i = start + html.length; i < kids.length; i++) {
            const k = kids[i];
            if (k.dataset.s) { k.dataset.s = +k.dataset.s + delta; k.dataset.e = +k.dataset.e + delta; }
          }
        }
        return kids.length;
      };
      // The last tagged block starting at or before `line` (blocks are in source order).
      const blockAt = (line) => {
        const kids = root().children;
        let lo = 0, hi = kids.length - 1, best = null;
        while (lo <= hi) {
          let mid = (lo + hi) >> 1, k = mid;
          while (k >= lo && !kids[k].dataset.s) k--;
          if (k < lo) { lo = mid + 1; continue; }
          if (+kids[k].dataset.s <= line) { best = kids[k]; lo = mid + 1; } else { hi = k - 1; }
        }
        return best;
      };
      window.ceScrollTo = (line) => {
        const b = blockAt(line);
        let y = 0;
        if (b) {
          const s = +b.dataset.s, e = +b.dataset.e, f = Math.min(1, Math.max(0, (line - s) / (e - s + 1)));
          y = b.offsetTop + f * b.offsetHeight;
        }
        window.scrollTo(0, Math.max(0, y - 8));
        ownY = window.scrollY;
      };
      window.addEventListener('scroll', () => {
        if (ticking) return;
        ticking = true;
        setTimeout(() => {
          ticking = false;
          if (Math.abs(window.scrollY - ownY) < 1) return;
          ownY = -1;
          const y = window.scrollY + 8, kids = root().children;
          let lo = 0, hi = kids.length - 1, best = -1;
          while (lo <= hi) { const mid = (lo + hi) >> 1; if (kids[mid].offsetTop <= y) { best = mid; lo = mid + 1; } else hi = mid - 1; }
          while (best >= 0 && !kids[best].dataset.s) best--;
          if (best < 0) return window.webkit.messageHandlers.ce.postMessage(1);
          const b = kids[best], s = +b.dataset.s, e = +b.dataset.e;
          const f = b.offsetHeight > 0 ? Math.min(1, (y - b.offsetTop) / b.offsetHeight) : 0;
          window.webkit.messageHandlers.ce.postMessage(s + f * (e - s + 1));
        }, 16);
      }, { passive: true });
    })();
    """

    static let css = """
    :root { color-scheme: light dark; --fg: #1f2328; --muted: #59636e; --border: #d1d9e0; --code: #f6f8fa; --link: #0969da; }
    @media (prefers-color-scheme: dark) {
      :root { --fg: #f0f6fc; --muted: #9198a1; --border: #3d444d; --code: #151b23; --link: #4493f8; }
      body { background: #0d1117; }
    }
    body { margin: 0; padding: 20px 28px 40vh; font: 15px/1.6 -apple-system, system-ui, sans-serif; color: var(--fg);
           word-wrap: break-word; }
    article { max-width: 860px; margin: 0 auto; }
    h1, h2, h3, h4, h5, h6 { margin: 1.4em 0 0.6em; line-height: 1.25; font-weight: 600; }
    h1 { font-size: 2em; border-bottom: 1px solid var(--border); padding-bottom: .3em; }
    h2 { font-size: 1.5em; border-bottom: 1px solid var(--border); padding-bottom: .3em; }
    h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: .875em; } h6 { font-size: .85em; color: var(--muted); }
    .b:first-child > :first-child { margin-top: 0; }
    p, ul, ol, blockquote, pre, table { margin: 0 0 1em; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    code, pre { font: 0.875em/1.45 ui-monospace, SFMono-Regular, Menlo, monospace; background: var(--code); border-radius: 6px; }
    code { padding: .2em .4em; }
    pre { padding: 14px 16px; overflow: auto; } pre code { padding: 0; background: none; font-size: 1em; }
    blockquote { padding: 0 1em; color: var(--muted); border-left: .25em solid var(--border); margin-left: 0; }
    table { border-collapse: collapse; display: block; overflow: auto; }
    th, td { border: 1px solid var(--border); padding: 6px 13px; } th { font-weight: 600; }
    img { max-width: 100%; }
    hr { border: 0; height: .25em; background: var(--border); margin: 1.5em 0; }
    ul.contains-task-list, li.task-list-item { list-style: none; } li.task-list-item input { margin: 0 .3em 0 -1.4em; }
    .footnotes { font-size: .875em; color: var(--muted); border-top: 1px solid var(--border); padding-top: 1em; }
    """
}

/// Forwards page messages without the user content controller retaining the preview.
private final class ScriptHandler: NSObject, WKScriptMessageHandler {
    weak var preview: MarkdownPreview?
    init(_ p: MarkdownPreview) { preview = p }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let line = message.body as? Double ?? (message.body as? Int).map(Double.init) else { return }
        MainActor.assumeIsolated { preview?.pageScrolled(line) }
    }
}

/// Serves `ce-file:` URLs (images and other local resources of the page) from inside `root`, the window's open
/// folder, and nothing else. Files are read off the main thread.
final class AssetSchemeHandler: NSObject, WKURLSchemeHandler {
    /// Real path of the folder files may come from; nil: none.
    @MainActor var root: String?
    @MainActor private var stopped: Set<ObjectIdentifier> = []
    nonisolated static let maxBytes = 64 << 20

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        MainActor.assumeIsolated {
            guard let url = task.request.url, let root, let path = Self.allowedPath(url.path, root: root) else {
                return task.didFailWithError(URLError(.noPermissionsToReadFile))
            }
            let id = ObjectIdentifier(task)
            nonisolated(unsafe) let task = task
            DispatchQueue.global(qos: .userInitiated).async {
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                let data = size <= Self.maxBytes ? FileManager.default.contents(atPath: path) : nil
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.stopped.remove(id) == nil else { return }
                        guard let data else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
                        let mime = UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType
                        task.didReceive(URLResponse(url: url, mimeType: mime ?? "application/octet-stream",
                                                    expectedContentLength: data.count, textEncodingName: nil))
                        task.didReceive(data)
                        task.didFinish()
                    }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        MainActor.assumeIsolated { _ = stopped.insert(ObjectIdentifier(task)) }
    }

    /// The real path of `path` if it is a file inside `root` (symbolic links and `..` resolved first). realpath(3),
    /// as for the folder's root: `resolvingSymlinksInPath` drops a leading `/private` (`/tmp`, `/var`).
    nonisolated static func allowedPath(_ path: String, root: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        let real = String(cString: p)
        let r = root.hasSuffix("/") ? root : root + "/"
        return real.hasPrefix(r) ? real : nil
    }
}
