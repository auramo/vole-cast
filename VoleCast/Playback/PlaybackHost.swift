import Foundation
import SwiftData

/// The store and the player, owned by the process rather than by a screen.
///
/// The player used to be `@State` inside `RootView`, which was fine while the
/// window was the only scene. CarPlay is a second scene with its own delegate,
/// instantiated by UIKit, which cannot be handed anything — and it has to drive
/// the *same* `AVPlayer`. Two players would mean two claims on one audio
/// session, and a car that does not know what the phone is playing.
///
/// So this is a singleton, and deliberately a thin one. Everything worth
/// testing — `PlayerModel`, the engine behind it, the queries — still takes its
/// dependencies by hand and is exercised that way; this only decides who holds
/// the one instance the app runs with.
@MainActor
final class PlaybackHost {
    static let shared = PlaybackHost()

    let container: ModelContainer
    let player: PlayerModel
    /// Episodes kept on this phone. Owned here beside the player, which plays
    /// their files, and the car, which goes through the same player.
    let downloads: DownloadStore
    private let arrivals: SyncArrivalWatcher

    /// The player the app runs with, built apart from `shared` so a test can
    /// build the same one against an in-memory store.
    ///
    /// It shares the store's `mainContext` with the views: the episodes it is
    /// asked to play come from their queries, and it has to be able to resolve
    /// them.
    static func makePlayer(
        for container: ModelContainer,
        playback: any AudioPlayback = AVPlayerAudioEngine(),
        downloads: DownloadStore
    ) -> PlayerModel {
        // Required, not defaulted: without it every row still says Downloaded
        // and everything streams, which nothing would notice until a flight.
        let player = PlayerModel(playback: playback, context: container.mainContext) {
            downloads.localURL(for: $0)
        }
        downloads.onLanded = { [weak player] key in player?.downloadLanded(key: key) }
        return player
    }

    /// In Application Support rather than Caches: iOS empties Caches when
    /// space runs low, and a download that vanished mid-flight would defeat
    /// the point. The store keeps it out of backups instead.
    static var downloadsDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
    }

    private init() {
        let container = VoleCastModelContainer.makeStore()
        self.container = container
        let downloader = BackgroundDownloader(directory: Self.downloadsDirectory)
        let downloads = DownloadStore(directory: Self.downloadsDirectory, downloader: downloader)
        self.downloads = downloads
        self.player = Self.makePlayer(for: container, downloads: downloads)
        // Before anything reads the store. Sync can leave two copies of one
        // show behind, and every screen below here would show both.
        DuplicateSubscriptions.merge(in: container.mainContext)
        // And episodes that lost their show to sync, so their plays are back
        // in History.
        DuplicateSubscriptions.foldOrphans(in: container.mainContext)
        // And from then on, episodes that sync delivers twice, as they land.
        self.arrivals = SyncArrivalWatcher(
            context: container.mainContext,
            storeURL: container.configurations.first?.url
        )
        arrivals.start()
        // The app is routinely killed while paused in the background, so the
        // bar has to be put back rather than assumed to survive. Done here
        // rather than when a view appears: whichever scene comes up first —
        // the window or the car — should find the player already loaded.
        player.restoreLastPlayed()
        removeExpiredDownloads()
    }

    /// At launch and whenever the app comes to the front, sparing whatever
    /// the player has loaded.
    func removeExpiredDownloads() {
        downloads.removeExpired(sparing: player.current?.id)
    }
}
