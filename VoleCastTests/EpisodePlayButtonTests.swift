import Testing
@testable import VoleCast

struct EpisodePlayButtonTests {

    @Test func aPartPlayedEpisodeShowsItsFraction() {
        #expect(EpisodePlayButton.ring(for: 0.5) == 0.5)
    }

    /// A ring too short to see reads as a rendering fault.
    @Test(arguments: [nil, 0.0, 0.01])
    func nothingOrBarelyStartedShowsNoRing(_ fraction: Double?) {
        #expect(EpisodePlayButton.ring(for: fraction) == nil)
    }

    /// Past the length an ad-inserted feed states, the listener is somewhere
    /// near the end of the real audio. Hiding the ring said "never started";
    /// a full one would read as a bar that stuck. So: nearly full.
    @Test func pastTheStatedEndShowsANearlyFullRing() {
        #expect(EpisodePlayButton.ring(for: 1) == EpisodePlayButton.nearlyFull)
        #expect(EpisodePlayButton.nearlyFull < 1)
    }

    /// The row's stored ring follows the shared rule, so it shows exactly when
    /// tapping the row would carry on from somewhere.
    @Test func theStoredRingFollowsTheResumeRule() {
        #expect(EpisodePlayButton.storedRing(position: 2016, duration: 1591, isPlayed: false) == EpisodePlayButton.nearlyFull)
        #expect(EpisodePlayButton.storedRing(position: 1790, duration: 1800, isPlayed: false) == nil)
        #expect(EpisodePlayButton.storedRing(position: 900, duration: 1800, isPlayed: false) == 0.5)
    }
}
