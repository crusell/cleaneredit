import Foundation

/// The look shared by the app's preview pane and the Quick Look extension, and the extension's page.
public enum MarkdownPage {
    /// Quick Look renders at most this much of a file.
    static let quickLookLimit = 1 << 20

    /// A self-contained page for the Markdown file at `url`. Its Content-Security-Policy blocks scripts and every
    /// load except `data:` images (Quick Look may read only the previewed file, so local images do not show).
    public static func quickLook(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = try file.read(upToCount: quickLookLimit + 1) ?? Data()
        let cut = data.count > quickLookLimit
        if cut { data = data.prefix(data.lastIndex(of: 0x0A) ?? quickLookLimit) }
        var s = "<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
        s += "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'\">"
        s += "<meta name=\"color-scheme\" content=\"light dark\"><style>\(css) body { padding-bottom: 28px; }</style></head><body><article>"
        for b in MarkdownRenderer.blocks(utf8(data)) { s += "<div class=\"b\">\(b.html)</div>" }
        if cut { s += "<hr><p>Only the first part of this file is shown.</p>" }
        return Data((s + "</article></body></html>").utf8)
    }

    /// Files that are not UTF-8 (UTF-16, Latin-1, ...) are converted with Foundation's encoding detection.
    private static func utf8(_ data: Data) -> [UInt8] {
        if String(data: data, encoding: .utf8) == nil {
            var text: NSString?
            if NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &text, usedLossyConversion: nil) != 0,
               let text { return Array((text as String).utf8) }
        }
        return Array(data)
    }

    public static let css = """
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
