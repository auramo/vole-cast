import Testing
import Foundation
@testable import VoleCast

struct DownloadRulesTests {

    private let audio = URL(string: "https://h.example.com/ep/1.mp3")!

    @Test func theSameEpisodeAlwaysGetsTheSameName() {
        let first = DownloadRules.fileName(for: "h|1", audioURL: audio, mimeType: nil)
        let second = DownloadRules.fileName(for: "h|1", audioURL: audio, mimeType: nil)

        #expect(first == second)
    }

    @Test func differentEpisodesGetDifferentNames() {
        let first = DownloadRules.fileName(for: "h|1", audioURL: audio, mimeType: nil)
        let second = DownloadRules.fileName(for: "h|2", audioURL: audio, mimeType: nil)

        #expect(first != second)
    }

    /// A guid can be a URL, full of slashes, so it never goes into a name as is.
    @Test func theNameIsSafeForTheFileSystem() {
        let name = DownloadRules.fileName(for: "h|https://h.example.com/?p=1", audioURL: audio, mimeType: nil)

        #expect(!name.contains("/"))
        #expect(!name.contains("|"))
    }

    /// AVFoundation goes by the extension to tell what a local file holds.
    @Test func theNameKeepsTheAudiosExtension() {
        let m4a = URL(string: "https://h.example.com/ep/1.m4a?token=abc")!

        #expect(DownloadRules.fileName(for: "h|1", audioURL: m4a, mimeType: nil).hasSuffix(".m4a"))
    }

    /// Plenty of hosts serve audio from a path with no extension.
    @Test func withoutAnExtensionTheTypeDecides() {
        let bare = URL(string: "https://h.example.com/listen/1")!

        #expect(DownloadRules.fileName(for: "h|1", audioURL: bare, mimeType: "audio/mp4").hasSuffix(".mp4"))
    }

    @Test func withNeitherItIsTakenForMP3() {
        let bare = URL(string: "https://h.example.com/listen/1")!

        #expect(DownloadRules.fileName(for: "h|1", audioURL: bare, mimeType: nil).hasSuffix(".mp3"))
    }

    @Test func aDownloadKeepsForTwentyNineDays() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let downloadedAt = now.addingTimeInterval(-29 * 24 * 3600)

        #expect(!DownloadRules.isExpired(downloadedAt: downloadedAt, now: now))
    }

    @Test func aDownloadExpiresAfterThirtyDays() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let downloadedAt = now.addingTimeInterval(-30 * 24 * 3600)

        #expect(DownloadRules.isExpired(downloadedAt: downloadedAt, now: now))
    }

    @Test func onlyTheOldOnesExpire() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let manifest = [
            "old": now.addingTimeInterval(-31 * 24 * 3600),
            "new": now.addingTimeInterval(-1 * 24 * 3600),
        ]

        #expect(DownloadRules.expired(in: manifest, now: now, sparing: nil) == ["old"])
    }

    /// Deleting the file under the player would break it the next time the
    /// engine rebuilds its item. It goes on the next pass instead.
    @Test func theEpisodeInThePlayerIsSpared() {
        let now = Date(timeIntervalSince1970: 1_000_000_000)
        let manifest = [
            "old": now.addingTimeInterval(-31 * 24 * 3600),
            "playing": now.addingTimeInterval(-40 * 24 * 3600),
        ]

        #expect(DownloadRules.expired(in: manifest, now: now, sparing: "playing") == ["old"])
    }
}
