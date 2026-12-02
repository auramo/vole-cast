import Foundation
import SwiftData

/// One row of the car's episode list.
///
/// A value rather than a `CPListItem`, for the reason `Playback/` speaks in
/// `PlayableEpisode`: the rules stay testable without the framework, and the
/// identifier is carried instead of the model, so nothing here can trap by
/// reading an `Episode` that unsubscribing has already deleted.
struct CarPlayRow: Equatable, Identifiable {
    let id: PersistentIdentifier
    let title: String
    /// The "ev.news · 3 days ago · 42 min" line.
    let subtitle: String
    /// Marks the episode the player is holding, so it is visibly the one the
    /// car is on.
    let isPlaying: Bool
    /// The episode's own picture when the feed gave it one, the show's
    /// otherwise — the same rule the phone's row follows. A string rather than
    /// a `URL` because that is how the models hold it, and resolving it is the
    /// scene's job, not this one's.
    let artworkURL: String?
    /// How far through, 0...1, or nil for a row with nothing to resume — for
    /// `CPListItem.playbackProgress`, the bar the car draws by the detail line.
    /// A first try showed no bar on a real head unit, and the fraction went
    /// into the text as a percentage; the bar has since been seen, and the
    /// percentage left so the line has room for the show's name.
    var progress: Double?
}

/// A titled group of rows. `title` is nil for a list that needs no heading.
struct CarPlaySection: Equatable {
    let title: String?
    let rows: [CarPlayRow]
    /// Carries a button on its heading's line that refreshes every feed. There
    /// because a list inside a tab bar loses its navigation bar buttons, and
    /// with them the refresh button the list used to carry.
    var offersRefresh = false
}

/// What selecting a row should do.
enum CarPlaySelection: Equatable {
    case playThenShowPlayer
    case resumeThenShowPlayer
    case showPlayer
}

/// The rules behind the car's list. Pure, so they can be checked without a
/// car, a template or an interface controller.
enum CarPlayLatestList {
    /// `String(localized:)`, not a plain literal: a bare `String` never
    /// reaches the string catalog, so these headings stayed English above
    /// Finnish rows until a photograph of the car screen showed it.
    ///
    /// Computed rather than stored so they are read in the language that is
    /// current when the car asks, not the one that was current the first time
    /// anything touched this type.
    static var continueTitle: String { String(localized: "Continue") }
    static var latestTitle: String { String(localized: "Latest") }
    /// Latest's heading while a refresh runs. The heading is the only text on
    /// the refresh button's line, so it is where the progress is said.
    static var refreshingTitle: String { String(localized: "Refreshing…") }

    /// The whole list: what you were in the middle of, then what is new.
    ///
    /// The current episode is given a row of its own rather than being left to
    /// its place in Latest. Two reasons, both learned from the car. CarPlay
    /// offers no route to the player from a list of its own; and the system's
    /// Now Playing screen stays empty until the app owns the audio session,
    /// which an episode restored at launch has never done — so it is invisible
    /// there. A restored episode may also be older than the twenty newest and
    /// have no row in Latest at all.
    static func sections(
        current: Episode?,
        at position: TimeInterval,
        latest: [Episode],
        isRefreshing: Bool = false
    ) -> [CarPlaySection] {
        let latestTitle = isRefreshing ? Self.refreshingTitle : Self.latestTitle
        guard let current else {
            // Still titled with nothing playing: the template above carries no
            // title, so this is the only thing naming the list.
            return [CarPlaySection(
                title: latestTitle, rows: rows(for: latest, current: nil), offersRefresh: true
            )]
        }

        let id = current.persistentModelID
        return [
            CarPlaySection(
                title: continueTitle,
                rows: [
                    CarPlayRow(
                        id: id,
                        title: current.title,
                        subtitle: detail(for: current, status: nil),
                        isPlaying: true,
                        artworkURL: artwork(for: current),
                        // The player's reading rather than the stored one,
                        // which is saved only every ten seconds and can be
                        // behind it.
                        progress: PlaybackProgress.fraction(
                            stored: position,
                            duration: current.duration,
                            isPlayed: current.isPlayed
                        )
                    )
                ]
            ),
            // One episode, one row: the same one in both sections would be two
            // things to read and two places to tap for one outcome.
            CarPlaySection(
                title: latestTitle,
                rows: rows(for: latest.filter { $0.persistentModelID != id }, current: nil),
                offersRefresh: true
            ),
        ]
    }

    static func rows(
        for episodes: [Episode],
        current: PersistentIdentifier?
    ) -> [CarPlayRow] {
        episodes.map { episode in
            CarPlayRow(
                id: episode.persistentModelID,
                title: episode.title,
                subtitle: detail(for: episode, status: nil),
                isPlaying: episode.persistentModelID == current,
                artworkURL: artwork(for: episode),
                progress: fraction(for: episode)
            )
        }
    }

    /// How far in, for the bar the car draws by a row.
    static func fraction(for episode: Episode) -> Double? {
        PlaybackProgress.fraction(
            stored: episode.playbackPosition,
            duration: episode.duration,
            isPlayed: episode.isPlayed
        )
    }

    /// One place, so the Continue row cannot drift from the Latest ones, nor
    /// History's rows from either.
    static func artwork(for episode: Episode) -> String? {
        episode.artworkURL ?? episode.podcast?.artworkURL
    }

    /// Tapping a row means "play this". For the episode already playing that
    /// would be a pause, which is not what a row means — `toggle` is wrong
    /// here. For the one loaded but paused, which is what the Continue row
    /// usually holds, it means carry on from where it was left.
    static func selection(isCurrent: Bool, isPlaying: Bool) -> CarPlaySelection {
        guard isCurrent else { return .playThenShowPlayer }
        return isPlaying ? .showPlayer : .resumeThenShowPlayer
    }

    /// A `CPListItem` has two lines where the phone's row has three, so the
    /// show shares the second one with the date and duration. Without it the
    /// car lists a column of episode titles and no sign of which show any of
    /// them came from.
    ///
    /// How far in you are is not said here: every row, Continue included,
    /// shows it as the bar the car draws beside this line, which leaves the
    /// line its room for the show's name. `status` is the word History puts
    /// here for a finished episode, which has no bar — first, because the
    /// car's fonts are large and not the app's to choose, and a line too long
    /// for them loses its end.
    static func detail(for episode: Episode, status: String?) -> String {
        let parts = [
            status,
            episode.podcast?.title,
            EpisodeSubtitle.text(published: episode.publishedAt, duration: episode.duration),
        ]
        // Same separator `EpisodeSubtitle` uses internally, and the same
        // reason for dropping empties: an orphan or an undated episode must
        // not be given a stray one.
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
