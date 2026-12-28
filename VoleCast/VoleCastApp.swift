import SwiftUI

@main
struct VoleCastApp: App {
    /// The store and the player both come from here, so that a second scene —
    /// the car — can be handed the same ones.
    private let host = PlaybackHost.shared

    var body: some Scene {
        WindowGroup {
            RootView(player: host.player, onBecomeActive: host.removeExpiredDownloads)
                .environment(host.downloads)
        }
        .modelContainer(host.container)
        // iOS relaunches the app, in the background, to say how downloads
        // went. The session itself was already rebuilt by the host, under the
        // same identifier; this only keeps the app awake until it has spoken.
        .backgroundTask(.urlSession(BackgroundDownloader.identifier)) {
            await host.downloader.deliverPendingEvents()
        }
    }
}
