import Testing
import Foundation
@testable import VoleCast

/// A stand-in for the background session: it records what it was asked to
/// fetch, and a test decides when, and whether, each one arrives.
@MainActor
final class FakeDownloader: Downloader {
    var onEvent: ((DownloadEvent) -> Void)?

    /// Where each requested download is to land, by key.
    private(set) var started: [String: URL] = [:]
    /// What each download was fetched from, by key.
    private(set) var sources: [String: URL] = [:]
    private(set) var startCount = 0
    private(set) var cancelled: [String] = []
    /// What `inFlight` reports: the keys a relaunched session still knows.
    var running: [String] = []
    /// Holds `inFlight`'s answer back until `answerInFlight`, as the real
    /// session does: it replies asynchronously.
    var answersLater = false
    private var pendingAnswer: (([String]) -> Void)?

    func start(key: String, from url: URL, to file: URL) {
        started[key] = file
        sources[key] = url
        startCount += 1
    }

    func cancel(key: String) {
        cancelled.append(key)
        started[key] = nil
    }

    func inFlight(_ completion: @escaping ([String]) -> Void) {
        if answersLater { pendingAnswer = completion } else { completion(running) }
    }

    func answerInFlight() {
        pendingAnswer?(running)
        pendingAnswer = nil
    }

    /// Lands the file where the real session would, then says so.
    func finish(_ key: String) throws {
        let file = try #require(started[key])
        try Data("audio".utf8).write(to: file)
        started[key] = nil
        onEvent?(.finished(key))
    }

    func fail(_ key: String) {
        started[key] = nil
        onEvent?(.failed(key))
    }
}
