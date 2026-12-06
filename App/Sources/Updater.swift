import Foundation
import Sparkle

/// Sparkle 2 for direct distribution (PLAN 4). Starts only when a feed URL is configured (`CEFeedURL` in
/// Info.plist, filled in when the appcast pipeline exists in Phase 8). Automatic checks stay off until the
/// opt-in prompt on second launch (later phase).
@MainActor
final class Updater {
    private let controller: SPUStandardUpdaterController
    private let delegate: FeedDelegate

    private init(feed: String) {
        delegate = FeedDelegate(feed: feed)
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil)
    }

    static func startIfConfigured() -> Updater? {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "CEFeedURL") as? String, !feed.isEmpty else { return nil }
        return Updater(feed: feed)
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }
}

final class FeedDelegate: NSObject, SPUUpdaterDelegate {
    let feed: String
    init(feed: String) { self.feed = feed }
    func feedURLString(for updater: SPUUpdater) -> String? { feed }
}
