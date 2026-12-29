import Testing
import Foundation
@testable import VoleCast

/// Each test gets its own directory, so nothing here touches the app's real
/// downloads and no test sees another's files.
@MainActor
struct DownloadStoreTests {

    private let directory = FileManager.default.temporaryDirectory
        // With a space, like the real one under "Application Support".
        .appending(path: "Download Store Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let audio = URL(string: "https://h.example.com/1.mp3")!
    private let start = Date(timeIntervalSince1970: 1_000_000_000)

    private func makeStore(
        _ downloader: FakeDownloader,
        now: @escaping () -> Date = { Date(timeIntervalSince1970: 1_000_000_000) }
    ) -> DownloadStore {
        DownloadStore(directory: directory, downloader: downloader, now: now)
    }

    private func files() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter { $0 != DownloadStore.manifestName }.sorted()
    }

    @Test func nothingIsDownloadedToBeginWith() {
        let store = makeStore(FakeDownloader())

        #expect(store.state(for: "h|1") == .none)
        #expect(store.localURL(for: "h|1") == nil)
    }

    @Test func startingADownloadShowsItUnderway() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)

        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        #expect(store.state(for: "h|1") == .downloading)
        #expect(store.localURL(for: "h|1") == nil)
        #expect(downloader.started["h|1"] != nil)
    }

    @Test func aFinishedDownloadPlaysFromItsFile() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        try downloader.finish("h|1")

        let file = try #require(store.localURL(for: "h|1"))
        #expect(store.state(for: "h|1") == .downloaded)
        #expect(file.isFileURL)
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    /// A second swipe while the first is still going must not fetch it twice.
    @Test func startingTwiceFetchesOnce() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)

        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        #expect(downloader.startCount == 1)
    }

    @Test func aFailedDownloadCanBeTriedAgain() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        downloader.fail("h|1")

        #expect(store.state(for: "h|1") == .none)
    }

    @Test func cancellingStopsTheDownload() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        store.cancel(key: "h|1")

        #expect(store.state(for: "h|1") == .none)
        #expect(downloader.cancelled == ["h|1"])
    }

    @Test func removingDeletesTheFile() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        try downloader.finish("h|1")

        store.remove(key: "h|1")

        #expect(store.state(for: "h|1") == .none)
        #expect(files().isEmpty)
    }

    @Test func aDownloadOutlivesTheApp() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        try downloader.finish("h|1")

        let relaunched = makeStore(FakeDownloader())

        #expect(relaunched.state(for: "h|1") == .downloaded)
        #expect(relaunched.localURL(for: "h|1") == store.localURL(for: "h|1"))
    }

    /// The session can finish while the app is suspended or gone, and only the
    /// file is left to say so.
    @Test func aDownloadThatFinishedWhileTheAppWasGoneCounts() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        let file = try #require(downloader.started["h|1"])
        try Data("audio".utf8).write(to: file)

        let relaunched = makeStore(FakeDownloader())

        #expect(relaunched.state(for: "h|1") == .downloaded)
    }

    @Test func aDownloadStillRunningAfterARelaunchStaysUnderway() {
        let store = makeStore(FakeDownloader())
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        let session = FakeDownloader()
        session.running = ["h|1"]

        let relaunched = makeStore(session)

        #expect(relaunched.state(for: "h|1") == .downloading)
    }

    @Test func aDownloadTheSessionLostIsForgotten() {
        let store = makeStore(FakeDownloader())
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        let relaunched = makeStore(FakeDownloader())

        #expect(relaunched.state(for: "h|1") == .none)
    }

    /// The session answers late. Only what was pending at launch can have
    /// been lost; a download asked for in the meantime is simply new.
    @Test func aDownloadStartedWhileTheSessionIsAskedIsKept() {
        makeStore(FakeDownloader()).start(key: "h|0", audioURL: audio, mimeType: nil)
        let session = FakeDownloader()
        session.answersLater = true
        let store = makeStore(session)

        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        session.answerInFlight()

        #expect(store.state(for: "h|1") == .downloading)
        #expect(store.state(for: "h|0") == .none)
    }

    /// Pending at launch, cancelled, and asked for again before the session
    /// answered: the answer is about the old task, not this one.
    @Test func aDownloadAskedForAgainWhileTheSessionIsAskedIsKept() {
        makeStore(FakeDownloader()).start(key: "h|0", audioURL: audio, mimeType: nil)
        let session = FakeDownloader()
        session.answersLater = true
        let store = makeStore(session)

        store.cancel(key: "h|0")
        store.start(key: "h|0", audioURL: audio, mimeType: nil)
        session.answerInFlight()

        #expect(store.state(for: "h|0") == .downloading)
    }

    /// A file nothing knows about can never be played or removed, so it goes.
    @Test func aStrayFileIsSweptAway() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: directory.appending(path: "stray.mp3"))

        _ = makeStore(FakeDownloader())

        #expect(files().isEmpty)
    }

    @Test func aMonthLaterTheDownloadIsGone() throws {
        var now = start
        let downloader = FakeDownloader()
        let store = makeStore(downloader, now: { now })
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        try downloader.finish("h|1")

        now = start.addingTimeInterval(DownloadRules.lifetime)
        store.removeExpired(sparing: nil)

        #expect(store.state(for: "h|1") == .none)
        #expect(files().isEmpty)
    }

    /// The month runs from when the download finished, not when it was asked
    /// for: a download that took a day still gets its thirty.
    @Test func theMonthStartsWhenTheDownloadLands() throws {
        var now = start
        let downloader = FakeDownloader()
        let store = makeStore(downloader, now: { now })
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        now = start.addingTimeInterval(24 * 3600)
        try downloader.finish("h|1")

        now = start.addingTimeInterval(DownloadRules.lifetime)
        store.removeExpired(sparing: nil)

        #expect(store.state(for: "h|1") == .downloaded)
    }

    @Test func theEpisodeInThePlayerOutlivesItsMonth() throws {
        var now = start
        let downloader = FakeDownloader()
        let store = makeStore(downloader, now: { now })
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        try downloader.finish("h|1")

        now = start.addingTimeInterval(DownloadRules.lifetime)
        store.removeExpired(sparing: "h|1")

        #expect(store.state(for: "h|1") == .downloaded)
    }

    // MARK: - Telling the player, and the listener

    /// A file deleted behind the store's back must not be handed to the
    /// player: it would fail even with a network, where streaming would work.
    @Test func aDownloadWhoseFileHasGoneIsNotPlayed() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        try downloader.finish("h|1")
        let file = try #require(store.localURL(for: "h|1"))

        try FileManager.default.removeItem(at: file)

        #expect(store.localURL(for: "h|1") == nil)
    }

    /// So an episode already in the player can move onto its file.
    @Test func aLandedDownloadIsAnnounced() throws {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        var landed: [String] = []
        store.onLanded = { landed.append($0) }
        store.start(key: "h|1", audioURL: audio, mimeType: nil)

        try downloader.finish("h|1")

        #expect(landed == ["h|1"])
    }

    /// Otherwise the dotted icon just vanishes, and nothing says before the
    /// flight that the episode is not on the phone.
    @Test func aFailedDownloadIsReportedByName() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil, title: "Episode One")

        downloader.fail("h|1")

        #expect(store.failure?.title == "Episode One")
    }

    @Test func aFailureCanBeDismissed() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil, title: "Episode One")
        downloader.fail("h|1")

        store.dismissFailure()

        #expect(store.failure == nil)
    }

    /// Cancelling is asked for, so it is no failure to tell anyone about.
    @Test func aCancelledDownloadIsNotAFailure() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)
        store.start(key: "h|1", audioURL: audio, mimeType: nil, title: "Episode One")

        store.cancel(key: "h|1")
        downloader.fail("h|1")

        #expect(store.failure == nil)
    }

    @Test func plainHTTPIsAskedForOverHTTPS() {
        let downloader = FakeDownloader()
        let store = makeStore(downloader)

        store.start(key: "h|1", audioURL: URL(string: "http://h.example.com/1.mp3")!, mimeType: nil)

        #expect(downloader.sources["h|1"]?.scheme == "https")
    }
}
