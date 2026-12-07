import Foundation
import Testing
@testable import MarkdownCore

@Suite struct MarkdownPageTests {
    private func page(_ data: Data) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ql-\(UUID().uuidString).md")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return String(decoding: try MarkdownPage.quickLook(url), as: UTF8.self)
    }

    @Test func rendersMarkdown() throws {
        let html = try page(Data("**bold**\n- hej\n- hej\n".utf8))
        #expect(html.contains("<strong>bold</strong>"))
        #expect(html.contains("<li>hej</li>"))
        #expect(html.contains("default-src 'none'"))
        #expect(try page(Data()).contains("<article></article>"))
    }

    @Test func convertsOtherEncodings() throws {
        #expect(try page(#require("# Åäö".data(using: .utf16))).contains("<h1>Åäö</h1>"))
        #expect(try page(#require("# Smörgås på ön".data(using: .isoLatin1))).contains("<h1>Smörgås på ön</h1>"))
    }

    @Test func cutsLargeFilesAtALine() throws {
        let line = "åäö line\n\n"
        let html = try page(Data(String(repeating: line, count: MarkdownPage.quickLookLimit / line.utf8.count + 10).utf8))
        #expect(html.contains("Only the first part"))
        #expect(!html.contains("\u{FFFD}"))
    }
}
