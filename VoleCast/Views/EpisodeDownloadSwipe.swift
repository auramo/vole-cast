import SwiftUI

/// The swipe that downloads an episode for a flight, or takes the download
/// away again.
///
/// One button whichever state it is in, so the swipe always does the obvious
/// next thing. VoiceOver offers swipe actions as the row's actions, so this
/// needs nothing more to be reachable.
private struct EpisodeDownloadSwipe: ViewModifier {
    let episode: Episode

    /// Optional so a preview without a store still draws.
    @Environment(DownloadStore.self) private var downloads: DownloadStore?

    func body(content: Content) -> some View {
        content.swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if let downloads {
                button(in: downloads)
            }
        }
    }

    @ViewBuilder
    private func button(in downloads: DownloadStore) -> some View {
        let key = episode.playableID
        switch downloads.state(for: key) {
        case .none:
            Button {
                guard let url = URL(string: episode.audioURL), url.host() != nil else { return }
                downloads.start(key: key, audioURL: url, mimeType: episode.audioMIMEType, title: episode.title)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .tint(.accentColor)
        case .downloading:
            Button {
                downloads.cancel(key: key)
            } label: {
                Label("Cancel Download", systemImage: "xmark.circle")
            }
            .tint(.gray)
        case .downloaded:
            Button(role: .destructive) {
                downloads.remove(key: key)
            } label: {
                Label("Remove Download", systemImage: "trash")
            }
        }
    }
}

extension View {
    func downloadSwipe(for episode: Episode) -> some View {
        modifier(EpisodeDownloadSwipe(episode: episode))
    }
}
