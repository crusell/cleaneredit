// Comment
import Foundation

/// Doc comment
@MainActor
final class Document: NSObject {
    private(set) var count = 0
    let name: String = "Untitled"

    init(name: String) {
        super.init()
    }

    func open(_ url: URL) async throws -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        print("\(data.count) bytes", 3.5, nil)
        return true
    }
}

enum Kind: Int { case a = 1, b }
