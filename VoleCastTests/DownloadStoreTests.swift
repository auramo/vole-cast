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

    /// The session answers late. A download asked for in the meantime is new,
    /// not one the session lost while the app was gone.
    @Test func aDownloadStartedWhileTheSessionIsAskedIsKept() {
        let session = FakeDownloader()
        session.answersLater = true
        let store = makeStore(session)

        store.start(key: "h|1", audioURL: audio, mimeType: nil)
        session.answerInFlight()

        #expect(store.state(for: "h|1") == .downloading)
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
}
