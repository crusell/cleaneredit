import MarkdownCore
import QuickLookUI

/// Quick Look (Space in Finder) for Markdown files: the rendered document, as HTML that Quick Look displays.
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        return QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 800, height: 900)) { _ in
            try MarkdownPage.quickLook(url)
        }
    }
}
