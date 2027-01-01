import Foundation
import SwiftData

/// Everything that writes playback state to the store, so the rules have one
/// home and the views stay free of persistence logic — the same arrangement as
/// `Subscriptions`.
@MainActor
enum PlaybackProgress {

    /// Below this, resuming would just replay the intro.
    ///
    /// `nonisolated`, like the pure rules that read it: an immutable
    /// `TimeInterval` is safe to ask for from anywhere.
    nonisolated static let nearStart: TimeInterval = 3
    /// Within this of the end, the episode counts as finished.
    nonisolated static let nearEnd: TimeInterval = 15
    /// How far playback must move before a position is written again.
    ///
    /// Deliberately coarse. `LatestEpisodesView` is driven by a `@Query`, and
    /// every write to an episode in its results invalidates that query and
    /// re-renders the list; once a second would be visible churn while someone
    /// is just browsing. Live progress in the UI comes from `PlayerModel`, not
    /// from the store, so writing rarely costs nothing on screen.
    static let writeInterval: TimeInterval = 10

    // MARK: - Rules

    /// Where playing this episode should actually start.
    ///
    /// Pure, so the rules can be checked without a store — and `nonisolated`
    /// so callers that are not on the main actor can ask. It reads its
    /// arguments and nothing else.
    nonisolated static func resumePosition(
        stored: TimeInterval,
        duration: TimeInterval?,
        isPlayed: Bool
    ) -> TimeInterval {
        guard !isPlayed, stored.isFinite, stored >= nearStart else { return 0 }
        // Finished, as near as the listener stopped.
        guard !isNearEnd(position: stored, duration: duration) else { return 0 }
        return stored
    }

    /// Whether stopping here counts as having finished.
    ///
    /// Outros and credits mean plenty of episodes are done with before the
    /// audio runs out. An episode no longer than the window is excluded: it is
    /// near its end from the first second, so being there says nothing.
    ///
    /// So is a position past the end. The duration may be the feed's, and
    /// feeds with ads stitched in state one shorter than the audio they serve,
    /// so being past it says the claim is wrong, not that the episode is done.
    /// Treating it as finished threw away the progress of anyone who listened
    /// past the stated length. The audio's own end still finishes it.
    nonisolated static func isNearEnd(position: TimeInterval, duration: TimeInterval?) -> Bool {
        guard position.isFinite, let duration, duration > nearEnd else { return false }
        return position > duration - nearEnd && position <= duration
    }

    /// How far through, 0...1, or nil when there is nothing worth drawing.
    ///
    /// Deliberately defined in terms of `resumePosition` rather than by a
    /// threshold of its own. That ties the mark to the behaviour: an episode
    /// shows progress exactly when playing it would carry on from somewhere,
    /// and shows none exactly when playing it would start from the beginning.
    /// A bar that disagreed with what tapping the row does would be worse than
    /// no bar.
    ///
    /// It therefore inherits both of that function's refusals — barely
    /// started, and finished — and adds one of its own: without a duration
    /// there is no fraction to take, however far in the position is. Past the
    /// stated end the ring is full, which is as near as anyone can tell.
    nonisolated static func fraction(
        stored: TimeInterval,
        duration: TimeInterval?,
        isPlayed: Bool
    ) -> Double? {
        let resume = resumePosition(stored: stored, duration: duration, isPlayed: isPlayed)
        guard resume > 0, let duration, duration > 0 else { return nil }
        return min(resume / duration, 1)
    }

    /// Whether a position has moved far enough to be worth a write.
    ///
    /// Any backwards move counts however small: that is a seek, and losing it
    /// would send the listener back to where they had just left.
    static func shouldWrite(position: TimeInterval, lastWritten: TimeInterval) -> Bool {
        guard position.isFinite else { return false }
        if position < lastWritten { return true }
        return position - lastWritten >= writeInterval
    }

    // MARK: - Writes

    static func record(position: TimeInterval, for episode: Episode, in context: ModelContext) {
        guard position.isFinite, position >= 0 else { return }
        episode.playbackPosition = position
        episode.lastPlayedAt = .now
    }

    /// An episode joins the listening history the moment audio actually flows,
    /// rather than when its position first crosses `writeInterval`. "I started
    /// this" is the event worth recording, and waiting ten seconds for it would
    /// lose every short listen — which is most of the ones you want to find
    /// again.
    ///
    /// The position is deliberately untouched: starting is not progress, and
    /// writing one here would overwrite a resume point with itself at best.
    static func markStarted(_ episode: Episode, in context: ModelContext) {
        episode.lastPlayedAt = .now
    }

    static func markPlayed(_ episode: Episode, in context: ModelContext) {
        episode.isPlayed = true
        // Zeroed together, so a replay starts clean and the fields cannot
        // contradict each other.
        episode.playbackPosition = 0
        episode.lastPlayedAt = .now
    }

    /// A finished episode being listened to again is an unfinished one, with
    /// the position left alone for playback to carry on writing.
    static func markReplaying(_ episode: Episode, in context: ModelContext) {
        episode.isPlayed = false
    }

    /// Note what this does *not* do: `lastPlayedAt` is left alone, so the
    /// episode stays in the listening history. That is deliberate — you did
    /// play it — but it is the decision to revisit if a "Mark as Unplayed"
    /// action ever ships and people expect it to forget the episode entirely.
    static func markUnplayed(_ episode: Episode, in context: ModelContext) {
        episode.isPlayed = false
        episode.playbackPosition = 0
    }

    /// The one place in the app that saves explicitly.
    ///
    /// Everywhere else relies on autosave, which is fine when the app is on
    /// screen. Background audio breaks that assumption: the app can be
    /// suspended while playing and killed later without another pass of the
    /// main runloop, taking the last few seconds of position with it. Called
    /// when the scene leaves `.active`, on interruption, and when an episode
    /// finishes, which is the moment the app is most likely to be suspended.
    static func flush(in context: ModelContext) {
        guard context.hasChanges else { return }
        try? context.save()
    }
}
