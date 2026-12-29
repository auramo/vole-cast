import Testing
import Foundation
import SwiftData
@testable import VoleCast

/// Serialized and sharing one container, per `TestContainer`'s rule. Each test
/// uses its own feed identity and guids so the shared store can't leak between
/// them.
@Suite(.serialized)
@MainActor
struct PlayerModelTests {

    private func makeShow(
        _ context: ModelContext,
        identity: String,
        episodes: [String]
    ) -> Podcast {
        let show = Podcast()
        show.feedURL = "https://\(identity)/feed.xml"
        show.feedIdentity = identity
        show.title = "Show \(identity)"
        context.insert(show)

        for guid in episodes {
            let episode = Episode(guid: guid, title: "Episode \(guid)", audioURL: "https://\(identity)/\(guid).mp3")
            episode.duration = 1800
            episode.podcast = show
            context.insert(episode)
        }
        return show
    }

    private func model(_ playback: FakeAudioPlayback, _ context: ModelContext) -> PlayerModel {
        PlayerModel(playback: playback, context: context)
    }

    @Test func playingAFreshEpisodeLoadsIt() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "a.example.com", episodes: ["a1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        #expect(fake.loaded?.audioURL.absoluteString == "https://a.example.com/a1.mp3")
        #expect(fake.loaded?.title == "Episode a1")
        #expect(fake.loaded?.showTitle == "Show a.example.com")
        #expect(player.isCurrent(episode))
    }

    /// Tapping the control on the episode that is already playing must pause
    /// it, not start it over.
    @Test func togglingTheCurrentEpisodePausesRatherThanReloading() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "b.example.com", episodes: ["b1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.forget()

        player.toggle(episode)

        #expect(fake.commands == [.pause])
    }

    @Test func togglingAPausedCurrentEpisodeResumes() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "c.example.com", episodes: ["c1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.paused))
        fake.forget()

        player.toggle(episode)

        #expect(fake.commands == [.play])
    }

    @Test func playingADifferentEpisodeSwitchesToIt() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "d.example.com", episodes: ["d1", "d2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "d1" })
        let second = try #require(episodes.first { $0.guid == "d2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.phase(.playing))
        player.toggle(second)

        #expect(fake.loaded?.audioURL.absoluteString == "https://d.example.com/d2.mp3")
        #expect(player.isCurrent(second))
        #expect(!player.isCurrent(first))
    }

    @Test func tracksPositionAndDurationFromTheEngine() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "e.example.com", episodes: ["e1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(42))
        fake.emit(.duration(2400))

        #expect(player.position == 42)
        #expect(player.duration == 2400)
    }

    /// The feed's claim is a placeholder so the scrubber has a range at once;
    /// the asset's real duration replaces it.
    @Test func theAssetsDurationBeatsTheFeeds() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "f.example.com", episodes: ["f1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        #expect(player.duration == 1800)

        fake.emit(.duration(1855))
        #expect(player.duration == 1855)
    }

    @Test func surfacesAFailure() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "g.example.com", episodes: ["g1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.failed(.offline)))

        #expect(player.error == .offline)
        #expect(!player.isBuffering)
    }

    @Test func clearsAFailureWhenSomethingElseIsPlayed() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "h.example.com", episodes: ["h1", "h2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "h1" })
        let second = try #require(episodes.first { $0.guid == "h2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.phase(.failed(.unplayable)))
        player.toggle(second)

        #expect(player.error == nil)
    }

    @Test func reportsBufferingSeparatelyFromPlaying() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "i.example.com", episodes: ["i1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.buffering))
        #expect(player.isBuffering)
        #expect(!player.isPlaying)

        fake.emit(.phase(.playing))
        #expect(!player.isBuffering)
        #expect(player.isPlaying)
    }

    /// Unsubscribing cascades the show's episodes away, and the player must let
    /// go before that happens or it will read a deleted model.
    @Test func stopsOnlyWhenTheShowBeingLeftIsTheOnePlaying() throws {
        let context = ModelContext(TestContainer.shared)
        let playing = makeShow(context, identity: "j.example.com", episodes: ["j1"])
        let other = makeShow(context, identity: "k.example.com", episodes: ["k1"])
        let episode = try #require(playing.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        player.stopIfPlaying(from: other)
        #expect(player.current != nil)

        player.stopIfPlaying(from: playing)
        #expect(player.current == nil)
        #expect(fake.commands.contains(.stop))
    }

    /// The bar's controls act on whatever is loaded, without an `Episode` in
    /// hand — it only has the snapshot.
    @Test func resumesAndPausesWhatIsLoadedWithoutAnEpisode() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "m.example.com", episodes: ["m1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.forget()

        player.pause()
        #expect(fake.commands == [.pause])

        fake.emit(.phase(.paused))
        fake.forget()
        player.resume()
        #expect(fake.commands == [.play])
    }

    @Test func resumeDoesNothingWithNothingLoaded() {
        let fake = FakeAudioPlayback()
        let player = model(fake, ModelContext(TestContainer.shared))

        player.resume()
        player.pause()

        #expect(fake.commands.isEmpty)
    }

    // MARK: - Persistence

    @Test func startsWhereItWasLeftOff() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "n.example.com", episodes: ["n1"])
        let episode = try #require(show.episodes?.first)
        episode.playbackPosition = 900
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        #expect(fake.loaded?.startAt == 900)
        #expect(player.position == 900)
    }

    /// Writing on every tick would invalidate the Latest query once a second.
    @Test func writesPositionOnTheGridRatherThanEveryTick() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "o.example.com", episodes: ["o1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        for second in 1...9 { fake.emit(.time(TimeInterval(second))) }
        #expect(episode.playbackPosition == 0)

        fake.emit(.time(10))
        #expect(episode.playbackPosition == 10)
    }

    /// Pausing is a moment worth keeping however little has moved.
    @Test func pausingWritesThePositionImmediately() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "p.example.com", episodes: ["p1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(7))
        #expect(episode.playbackPosition == 0)

        player.pause()
        #expect(episode.playbackPosition == 7)
    }

    @Test func switchingEpisodesKeepsWhereTheOutgoingOneGotTo() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "q.example.com", episodes: ["q1", "q2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "q1" })
        let second = try #require(episodes.first { $0.guid == "q2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.time(123))
        player.toggle(second)

        #expect(first.playbackPosition == 123)
    }

    @Test func reachingTheEndMarksItPlayedAndClearsThePosition() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "r.example.com", episodes: ["r1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1700))
        fake.emit(.reachedEnd)

        #expect(episode.isPlayed)
        #expect(episode.playbackPosition == 0)
    }

    /// Nothing else writes when the audio runs out with the phone locked: the
    /// app can be suspended right after, and autosave may never get its pass.
    @Test func reachingTheEndSavesStraightAway() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "ra.example.com", episodes: ["ra1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.reachedEnd)

        #expect(episode.isPlayed)
        #expect(!context.hasChanges)
    }

    @Test func switchingAwayNearTheEndMarksItPlayed() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "rb.example.com", episodes: ["rb1", "rb2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "rb1" })
        let second = try #require(episodes.first { $0.guid == "rb2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.time(1790))
        player.toggle(second)

        #expect(first.isPlayed)
        #expect(first.playbackPosition == 0)
        #expect(!second.isPlayed)
    }

    @Test func switchingAwayEarlierLeavesItPartPlayed() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "rc.example.com", episodes: ["rc1", "rc2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "rc1" })
        let second = try #require(episodes.first { $0.guid == "rc2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.time(1700))
        player.toggle(second)

        #expect(!first.isPlayed)
        #expect(first.playbackPosition == 1700)
    }

    @Test func pausingNearTheEndMarksItPlayedAndSaves() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "rd.example.com", episodes: ["rd1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1790))
        player.pause()

        #expect(episode.isPlayed)
        #expect(episode.playbackPosition == 0)
        #expect(!context.hasChanges)
    }

    /// A pause from the lock screen reaches the model only as a phase change,
    /// so leaving the app is the first chance to notice it.
    @Test func leavingTheAppPausedNearTheEndMarksItPlayed() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "re.example.com", episodes: ["re1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1790))
        fake.emit(.phase(.paused))
        player.flush()

        #expect(episode.isPlayed)
    }

    /// Still playing means the real end is coming, and it will say so itself.
    @Test func leavingTheAppWhilePlayingNearTheEndWaitsForTheEnd() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "rf.example.com", episodes: ["rf1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.emit(.time(1790))
        player.flush()

        #expect(!episode.isPlayed)
        #expect(episode.playbackPosition == 1790)
    }

    /// A clip shorter than the window is near its end from the first second,
    /// so the window says nothing about it.
    @Test func pausingAVeryShortEpisodeDoesNotFinishIt() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "rg.example.com", episodes: ["rg1"])
        let episode = try #require(show.episodes?.first)
        episode.duration = 10
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(8))
        player.pause()

        #expect(!episode.isPlayed)
    }

    // MARK: - Replaying

    private func finishedEpisode(
        _ context: ModelContext,
        identity: String
    ) throws -> Episode {
        let show = makeShow(context, identity: identity, episodes: ["\(identity)-1"])
        let episode = try #require(show.episodes?.first)
        episode.isPlayed = true
        try context.save()
        return episode
    }

    /// Only once audio flows: a dead enclosure must not cost it the mark.
    @Test func replayingClearsTheMarkOnceAudioFlows() throws {
        let context = ModelContext(TestContainer.shared)
        let episode = try finishedEpisode(context, identity: "s1.example.com")
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        #expect(episode.isPlayed)

        fake.emit(.phase(.playing))
        #expect(!episode.isPlayed)
    }

    /// The point of clearing it: a replay left halfway is a part-played
    /// episode, and comes back from where it stopped.
    @Test func aReplayLeftHalfwayResumesFromThere() throws {
        let context = ModelContext(TestContainer.shared)
        let episode = try finishedEpisode(context, identity: "s2.example.com")
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.emit(.time(600))
        player.pause()

        let later = FakeAudioPlayback()
        model(later, context).toggle(episode)
        #expect(later.loaded?.startAt == 600)
    }

    /// `load` ignores the episode it already has, so this has to be a seek.
    @Test func tappingTheFinishedEpisodeStillInThePlayerRestartsIt() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "s3.example.com", episodes: ["s3-1"])
        let episode = try #require(show.episodes?.first)
        try context.save()
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.reachedEnd)
        fake.forget()
        player.toggle(episode)

        #expect(fake.commands == [.seek(0), .play])
        #expect(player.position == 0)
    }

    /// A play command from the lock screen, with nothing left to play.
    @Test func aPlayCommandAtTheVeryEndKeepsTheMark() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "s4.example.com", episodes: ["s4-1"])
        let episode = try #require(show.episodes?.first)
        try context.save()
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.reachedEnd)
        fake.emit(.phase(.playing))

        #expect(episode.isPlayed)
    }

    @Test func carryingOnAfterPausingNearTheEndFinishesAgainOnTheNextPause() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "s5.example.com", episodes: ["s5-1"])
        let episode = try #require(show.episodes?.first)
        try context.save()
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1790))
        player.pause()
        #expect(episode.isPlayed)

        fake.emit(.phase(.playing))
        #expect(!episode.isPlayed)

        fake.emit(.time(1795))
        player.pause()
        #expect(episode.isPlayed)
    }

    @Test func scrubbingBackFromTheEndClearsTheMark() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "s6.example.com", episodes: ["s6-1"])
        let episode = try #require(show.episodes?.first)
        try context.save()
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.reachedEnd)
        player.seek(to: 600)

        #expect(!episode.isPlayed)
        #expect(episode.playbackPosition == 600)
    }

    /// A call or an alarm can be followed by the app being killed, so the
    /// position has to be down before control is handed back.
    @Test func anInterruptionWritesThePosition() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "s.example.com", episodes: ["s1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(55))
        fake.emit(.interrupted(resumable: true))

        #expect(episode.playbackPosition == 55)
    }

    @Test func aFinishedEpisodePlayedAgainStartsFromTheBeginning() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "t.example.com", episodes: ["t1"])
        let episode = try #require(show.episodes?.first)
        episode.isPlayed = true
        episode.playbackPosition = 0
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        #expect(fake.loaded?.startAt == 0)
    }

    /// Reaching the end zeroes the position, but the player is still sitting at
    /// the duration. A flush after that — which every backgrounding does — used
    /// to write the duration straight back onto an episode that had just been
    /// marked played, leaving `isPlayed` true with a position on it: exactly
    /// the contradiction the two fields are kept in step to avoid.
    @Test func finishingThenBackgroundingKeepsItFinished() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "z.example.com", episodes: ["z1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1700))
        fake.emit(.reachedEnd)

        player.flush()

        #expect(episode.isPlayed)
        #expect(episode.playbackPosition == 0)
    }

    /// Scrubbing back from the end is a deliberate "actually, play me that
    /// again", so recording has to start up once more.
    @Test func seekingBackAfterTheEndRecordsAgain() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "za.example.com", episodes: ["za1"])
        let episode = try #require(show.episodes?.first)
        // Finishing saves, and a first save swaps an unsaved episode's temporary
        // identifier for its permanent one. Real episodes are long past that.
        try context.save()
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.time(1700))
        fake.emit(.reachedEnd)

        player.seek(to: 600)

        #expect(episode.playbackPosition == 600)
    }

    /// Starting something else must not inherit the finished episode's silence.
    @Test func playingAnotherEpisodeAfterOneFinishesRecordsNormally() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "zb.example.com", episodes: ["zb1", "zb2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "zb1" })
        let second = try #require(episodes.first { $0.guid == "zb2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.reachedEnd)
        player.toggle(second)
        fake.emit(.time(30))

        #expect(second.playbackPosition == 30)
    }

    // MARK: - Reaching the stored episode

    /// The player holds a snapshot, not the model. Opening the episode's own
    /// screen from the player needs the real thing back.
    @Test func handsBackTheStoredEpisodeItIsPlaying() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "zc.example.com", episodes: ["zc1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        #expect(player.currentEpisode?.persistentModelID == episode.persistentModelID)
    }

    @Test func hasNoStoredEpisodeWhenNothingIsLoaded() {
        let fake = FakeAudioPlayback()
        let player = model(fake, ModelContext(TestContainer.shared))

        #expect(player.currentEpisode == nil)
    }

    @Test func hasNoStoredEpisodeAfterStopping() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "zd.example.com", episodes: ["zd1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        player.stop()

        #expect(player.currentEpisode == nil)
    }

    /// Unsubscribing cascades the episode away while the bar may still be
    /// showing its snapshot. Asking for the model then must come back empty
    /// rather than trap.
    @Test func hasNoStoredEpisodeOnceItHasBeenDeleted() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "ze.example.com", episodes: ["ze1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        context.delete(episode)
        try context.save()

        #expect(player.currentEpisode == nil)
    }

    // MARK: - History

    @Test func startingPlaybackPutsTheEpisodeInHistoryAtOnce() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "u.example.com", episodes: ["u1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))

        #expect(episode.lastPlayedAt != nil)
        // Stamping must not invent progress that was never listened to.
        #expect(episode.playbackPosition == 0)
    }

    /// The bug this whole rule exists for: three seconds then switching away
    /// used to leave no trace at all, because the position hadn't moved far
    /// enough to cross the write interval.
    @Test func aShortListenStillCountsWhenSwitchingAway() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "v.example.com", episodes: ["v1", "v2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "v1" })
        let second = try #require(episodes.first { $0.guid == "v2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.phase(.playing))
        fake.emit(.time(3))
        player.toggle(second)
        fake.emit(.phase(.playing))

        let firstPlayed = try #require(first.lastPlayedAt)
        let secondPlayed = try #require(second.lastPlayedAt)
        // Not `<`: two reads of `Date.now` this close together can tie.
        #expect(firstPlayed <= secondPlayed)
    }

    /// Switching away used to lose up to ten seconds of position.
    @Test func switchingAwayKeepsAPositionBelowTheWriteGrid() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "w.example.com", episodes: ["w1", "w2"])
        let episodes = try #require(show.episodes)
        let first = try #require(episodes.first { $0.guid == "w1" })
        let second = try #require(episodes.first { $0.guid == "w2" })
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(first)
        fake.emit(.time(3))
        player.toggle(second)

        #expect(first.playbackPosition == 3)
    }

    /// "Played" means audio happened. A dead enclosure that never made a sound
    /// is not something you listened to.
    @Test func anEpisodeThatFailsToLoadStaysOutOfHistory() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "x.example.com", episodes: ["x1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.failed(.offline)))

        #expect(episode.lastPlayedAt == nil)
    }

    /// `.playing` is re-emitted on every resume, and re-stamping there would
    /// shuffle History every time someone paused.
    @Test func resumingDoesNotRestampTheStart() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "y.example.com", episodes: ["y1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)
        fake.emit(.phase(.playing))
        let firstStamp = try #require(episode.lastPlayedAt)

        fake.emit(.phase(.paused))
        episode.lastPlayedAt = Date(timeIntervalSince1970: 0)
        fake.emit(.phase(.playing))

        // Left where the pause put it, rather than stamped a second time.
        #expect(episode.lastPlayedAt == Date(timeIntervalSince1970: 0))
        #expect(firstStamp > Date(timeIntervalSince1970: 0))
    }

    @Test func refusesAnEpisodeWithNoUsableAudioURL() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "l.example.com", episodes: ["l1"])
        let episode = try #require(show.episodes?.first)
        episode.audioURL = ""
        let fake = FakeAudioPlayback()
        let player = model(fake, context)

        player.toggle(episode)

        #expect(fake.commands.isEmpty)
        #expect(player.current == nil)
    }

    // MARK: - Downloads

    /// Downloaded for a flight, so it has to play with no network at all.
    @Test func aDownloadedEpisodePlaysFromItsFile() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "dl.example.com", episodes: ["dl1"])
        let episode = try #require(show.episodes?.first)
        let file = URL(filePath: "/downloads/dl1.mp3")
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { key in
            key == episode.playableID ? file : nil
        }

        player.toggle(episode)

        #expect(fake.loaded?.audioURL == file)
    }

    @Test func anEpisodeNotDownloadedStreams() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "dm.example.com", episodes: ["dm1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { _ in nil }

        player.toggle(episode)

        #expect(fake.loaded?.audioURL.absoluteString == "https://dm.example.com/dm1.mp3")
    }

    /// Progress belongs to the episode, not to where its audio comes from:
    /// streamed, then downloaded, then streamed again once the download is
    /// gone, it carries on each time and finishes as one episode.
    @Test func progressCarriesAcrossStreamingAndTheDownload() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "dp.example.com", episodes: ["dp1", "dp2"])
        let episodes = try #require(show.episodes).sorted { $0.guid < $1.guid }
        let (episode, other) = (episodes[0], episodes[1])
        let file = URL(filePath: "/downloads/dp1.mp3")
        var downloaded: URL?
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { key in
            key == episode.playableID ? downloaded : nil
        }

        // Streamed for ten minutes.
        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.emit(.time(600))
        player.play(other)

        // Downloaded, and played on from the file.
        downloaded = file
        player.toggle(episode)
        #expect(fake.loaded?.audioURL == file)
        #expect(fake.loaded?.startAt == 600)
        fake.emit(.phase(.playing))
        fake.emit(.time(1200))
        player.play(other)

        // The download removed, and streamed on again.
        downloaded = nil
        player.toggle(episode)
        #expect(fake.loaded?.audioURL.absoluteString == "https://dp.example.com/dp1.mp3")
        #expect(fake.loaded?.startAt == 1200)
        fake.emit(.phase(.playing))
        fake.emit(.time(1800))
        fake.emit(.reachedEnd)

        #expect(episode.isPlayed)
        #expect(episode.playbackPosition == 0)
    }

    /// Streaming at the gate when the download lands: it moves onto the file
    /// where it is, so the flight does not cut it off when the buffer runs out.
    @Test func aDownloadLandingMidStreamMovesOntoTheFile() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "dq.example.com", episodes: ["dq1"])
        let episode = try #require(show.episodes?.first)
        let file = URL(filePath: "/downloads/dq1.mp3")
        var downloaded: URL?
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { _ in downloaded }
        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.emit(.time(300))
        fake.forget()

        downloaded = file
        player.downloadLanded(key: episode.playableID)

        #expect(fake.loaded?.audioURL == file)
        #expect(fake.loaded?.startAt == 300)
    }

    /// Paused, it must not start playing by itself; the file is taken up the
    /// next time it is played.
    @Test func aDownloadLandingWhilePausedIsUsedOnTheNextPlay() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "dr.example.com", episodes: ["dr1"])
        let episode = try #require(show.episodes?.first)
        let file = URL(filePath: "/downloads/dr1.mp3")
        var downloaded: URL?
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { _ in downloaded }
        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.emit(.time(300))
        player.pause()
        fake.emit(.phase(.paused))
        fake.forget()

        downloaded = file
        player.downloadLanded(key: episode.playableID)
        #expect(fake.commands.isEmpty)

        player.toggle(episode)

        #expect(fake.loaded?.audioURL == file)
        #expect(fake.loaded?.startAt == 300)
    }

    @Test func anotherEpisodesDownloadLeavesThePlayerAlone() throws {
        let context = ModelContext(TestContainer.shared)
        let show = makeShow(context, identity: "ds.example.com", episodes: ["ds1"])
        let episode = try #require(show.episodes?.first)
        let fake = FakeAudioPlayback()
        let player = PlayerModel(playback: fake, context: context) { _ in URL(filePath: "/downloads/x.mp3") }
        player.toggle(episode)
        fake.emit(.phase(.playing))
        fake.forget()

        player.downloadLanded(key: "elsewhere|x")

        #expect(fake.commands.isEmpty)
    }
}
