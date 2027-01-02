import Testing
import Foundation
import SwiftData
@testable import VoleCast

/// Its own container per test rather than `TestContainer`: restoring asks the
/// store for the most recently played episode across everything, so another
/// suite's episodes would answer the question instead.
@Suite(.serialized)
@MainActor
struct PlayerRestoreTests {

    private func makeEpisode(
        _ context: ModelContext,
        guid: String,
        playedAt: Date?,
        position: TimeInterval = 0,
        isPlayed: Bool = false
    ) -> Episode {
        let show = Podcast(feedURL: "https://s.example.com/feed", feedIdentity: "s", title: "Show")
        context.insert(show)
        let episode = Episode(guid: guid, title: "Episode \(guid)", audioURL: "https://a.example.com/\(guid).mp3")
        episode.duration = 1800
        episode.lastPlayedAt = playedAt
        episode.playbackPosition = position
        episode.isPlayed = isPlayed
        episode.podcast = show
        context.insert(episode)
        return episode
    }

    /// The app is killed while paused far more often than anyone notices — a
    /// few hours in the background is enough. The bar has to come back.
    @Test func restoresTheLastPlayedEpisode() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r1", playedAt: .now, position: 900)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(player.current?.title == "Episode r1")
        #expect(player.position == 900)
        #expect(player.duration == 1800)
    }

    /// Restoring must not make a sound. The app has just launched, possibly in
    /// someone's pocket.
    @Test func restoringDoesNotStartPlaying() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r2", playedAt: .now, position: 900)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(fake.commands.isEmpty)
        #expect(!player.isPlaying)
    }

    /// Pressing play in the car, or on the lock screen, reaches the engine
    /// while it still has nothing loaded. It asks rather than silently doing
    /// nothing, and the answer is the episode sitting in the bar.
    @Test func aPlayRequestLoadsTheRestoredEpisodeWhereItWasLeft() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r6", playedAt: .now, position: 900)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.restoreLastPlayed()

        fake.emit(.playRequested)

        #expect(fake.loaded?.startAt == 900)
        #expect(fake.loaded?.audioURL.absoluteString == "https://a.example.com/r6.mp3")
    }

    /// With nothing waiting to be handed over, a play request is a command for
    /// something we do not have. Acting on it would mean reloading whatever is
    /// already playing — and `resume` calling `play` again would be a loop.
    @Test func aPlayRequestWithNothingRestoredIsIgnored() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        let episode = makeEpisode(context, guid: "r7", playedAt: nil)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.toggle(episode)
        fake.forget()

        fake.emit(.playRequested)

        #expect(fake.commands.isEmpty)
    }

    /// The engine was never given the episode, so resuming has to hand it over
    /// rather than just asking it to play.
    @Test func resumingARestoredEpisodeLoadsItWhereItWasLeft() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r3", playedAt: .now, position: 900)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.restoreLastPlayed()

        player.resume()

        #expect(fake.loaded?.startAt == 900)
        #expect(fake.loaded?.audioURL.absoluteString == "https://a.example.com/r3.mp3")
    }

    /// Ad-inserted feeds state a duration shorter than the audio they serve,
    /// so a position past it is real progress, and playing carries on there.
    @Test func anEpisodePastItsStatedLengthResumesWhereItWasLeft() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r12", playedAt: .now, position: 2016)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.restoreLastPlayed()

        player.resume()

        #expect(fake.loaded?.startAt == 2016)
    }

    /// Restored, never played, and the app backgrounded: that is not the
    /// listener stopping near the end, whatever the feed's length says.
    @Test func leavingTheAppDoesNotFinishAnEpisodePastItsStatedLength() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        let episode = makeEpisode(context, guid: "r13", playedAt: .now, position: 2016)
        let player = PlayerModel(playback: FakeAudioPlayback(), context: context)
        player.restoreLastPlayed()

        player.flush()

        #expect(!episode.isPlayed)
        #expect(episode.playbackPosition == 2016)
    }

    /// Restored at launch, then downloaded before it was ever played: the
    /// file is asked for when the engine is handed the episode, not before.
    @Test func resumingARestoredEpisodeFindsADownloadMadeSince() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        let episode = makeEpisode(context, guid: "r4", playedAt: .now, position: 900)
        let file = URL(filePath: "/downloads/r4.mp3")
        var downloaded: URL?
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { key in
            key == episode.playableID ? downloaded : nil
        }
        player.restoreLastPlayed()

        downloaded = file
        player.resume()

        #expect(fake.loaded?.audioURL == file)
        #expect(fake.loaded?.startAt == 900)
    }

    @Test func picksTheMostRecentlyPlayed() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "older", playedAt: Date(timeIntervalSince1970: 1000))
        _ = makeEpisode(context, guid: "newer", playedAt: Date(timeIntervalSince1970: 2000))
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(player.current?.title == "Episode newer")
    }

    @Test func restoresNothingWhenNothingWasEverPlayed() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "never", playedAt: nil)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(player.current == nil)
    }

    /// Restoring is a launch-time act. It must never elbow aside something
    /// that is already loaded.
    @Test func leavesAnAlreadyLoadedEpisodeAlone() throws {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        let playing = makeEpisode(context, guid: "playing", playedAt: Date(timeIntervalSince1970: 1000))
        _ = makeEpisode(context, guid: "other", playedAt: Date(timeIntervalSince1970: 9000))
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.toggle(playing)
        player.restoreLastPlayed()

        #expect(player.current?.title == "Episode playing")
    }

    /// The bar stays put until something else is started — which is the only
    /// thing that should replace it.
    @Test func startingAnotherEpisodeReplacesTheRestoredOne() throws {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "restored", playedAt: .now, position: 900)
        let next = makeEpisode(context, guid: "next", playedAt: nil)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.restoreLastPlayed()

        player.toggle(next)

        #expect(player.current?.title == "Episode next")
        #expect(player.isCurrent(next))
    }

    /// Scrubbing before pressing play should start from where you dragged to,
    /// not from where the episode was left.
    @Test func seekingBeforeResumingMovesWhereItWillStart() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "r4", playedAt: .now, position: 900)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)
        player.restoreLastPlayed()

        player.seek(to: 120)
        player.resume()

        #expect(player.position == 120)
        #expect(fake.loaded?.startAt == 120)
    }

    /// The exception to "the bar stays". Something you listened all the way
    /// through is finished business — there is nothing to come back to, so the
    /// player goes away entirely.
    @Test func doesNotRestoreAFinishedEpisode() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(context, guid: "done", playedAt: .now, position: 0, isPlayed: true)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(player.current == nil)
        #expect(fake.commands.isEmpty)
    }

    /// And it does not quietly reach further back for something older either:
    /// the most recent thing you played was finished, so there is nothing
    /// waiting for you.
    @Test func doesNotReachPastAFinishedEpisodeForAnOlderOne() {
        let context = ModelContext(VoleCastModelContainer.makeInMemory())
        _ = makeEpisode(
            context, guid: "half", playedAt: Date(timeIntervalSince1970: 1000), position: 900
        )
        _ = makeEpisode(
            context, guid: "done", playedAt: Date(timeIntervalSince1970: 9000), isPlayed: true
        )
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context)

        player.restoreLastPlayed()

        #expect(player.current == nil)
    }
}
