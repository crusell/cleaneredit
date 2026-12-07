import Foundation
import Sparkle

/// Sparkle 2 for direct distribution (PLAN 4). Starts only when a feed URL is configured (`CEFeedURL` in
/// Info.plist, from the `CE_FEED_URL` build setting the release script sets; empty in ad-hoc builds). Automatic
/// checks are opt-in: with `SUEnableAutomaticChecks` absent from Info.plist, Sparkle asks on the second launch.
/// Settings › General shows the choice afterwards.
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

    var automaticallyChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }
}

final class FeedDelegate: NSObject, SPUUpdaterDelegate {
    let feed: String
    init(feed: String) { self.feed = feed }
    func feedURLString(for updater: SPUUpdater) -> String? { feed }
}
