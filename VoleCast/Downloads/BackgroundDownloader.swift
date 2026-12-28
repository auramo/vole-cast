import Foundation
import os

/// Fetches episodes through a background `URLSession`, so a download carries
/// on with the phone locked in a pocket at the gate, and finishes even if the
/// app is suspended or killed meanwhile.
///
/// A background session outlives the process, so nothing it needs may live
/// only in memory: each task carries its key and file name in its
/// `taskDescription`, and the directory is found afresh — the app container's
/// path can change between launches.
@MainActor
final class BackgroundDownloader: NSObject, Downloader {
    static let identifier = "\(Bundle.main.bundleIdentifier ?? "VoleCast").downloads"

    nonisolated private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "VoleCast",
        category: "Downloads"
    )

    var onEvent: ((DownloadEvent) -> Void)?

    nonisolated private let directory: URL
    private var session: URLSession!
    /// Waiting for the session to deliver what it gathered while the app was
    /// gone, so iOS is not told the app is done before it is.
    private var eventsWaiter: CheckedContinuation<Void, Never>?
    private var eventsDelivered = false

    init(directory: URL) {
        self.directory = directory
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        // Asked for by hand, so it goes now and over any network: the swipe
        // may well be made at the airport.
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.sessionSendsLaunchEvents = true
        configuration.httpAdditionalHeaders = ["User-Agent": AppURLSession.userAgent]
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func start(key: String, from url: URL, to file: URL) {
        let task = session.downloadTask(with: url)
        task.taskDescription = Ticket(key: key, file: file.lastPathComponent).encoded
        task.resume()
    }

    func cancel(key: String) {
        session.getAllTasks { tasks in
            for task in tasks where Ticket(task.taskDescription)?.key == key {
                task.cancel()
            }
        }
    }

    func inFlight(_ completion: @escaping ([String]) -> Void) {
        Task {
            let keys = await session.allTasks
                .filter { $0.state == .running || $0.state == .suspended }
                .compactMap { Ticket($0.taskDescription)?.key }
            completion(keys)
        }
    }

    /// For the app's `.backgroundTask(.urlSession)`: iOS relaunched it to hear
    /// how downloads went, and this returns once the session has said.
    func deliverPendingEvents() async {
        guard !eventsDelivered else {
            eventsDelivered = false
            return
        }
        await withCheckedContinuation { eventsWaiter = $0 }
    }

    private func report(_ event: DownloadEvent) {
        onEvent?(event)
    }

    private func eventsFinished() {
        if let eventsWaiter {
            self.eventsWaiter = nil
            eventsWaiter.resume()
        } else {
            eventsDelivered = true
        }
    }
}

extension BackgroundDownloader: URLSessionDownloadDelegate {
    /// The file has to be moved before this returns: the session deletes it
    /// straight after.
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let ticket = Ticket(downloadTask.taskDescription) else { return }
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            Self.log.error("Download answered \(response.statusCode)")
            Task { @MainActor in self.report(.failed(ticket.key)) }
            return
        }
        let destination = directory.appending(path: ticket.file)
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            Task { @MainActor in self.report(.finished(ticket.key)) }
        } catch {
            Self.log.error("Could not keep a download: \(error.localizedDescription)")
            Task { @MainActor in self.report(.failed(ticket.key)) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let ticket = Ticket(task.taskDescription) else { return }
        // Cancelled from here, and already forgotten by the store.
        if (error as? URLError)?.code == .cancelled { return }
        Self.log.error("Download failed: \(error.localizedDescription)")
        Task { @MainActor in self.report(.failed(ticket.key)) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in self.eventsFinished() }
    }
}

/// What a task carries to say which episode it is for and where it lands.
private struct Ticket: Codable {
    let key: String
    let file: String

    init(key: String, file: String) {
        self.key = key
        self.file = file
    }

    init?(_ description: String?) {
        guard let data = description?.data(using: .utf8),
              let ticket = try? JSONDecoder().decode(Ticket.self, from: data)
        else { return nil }
        self = ticket
    }

    var encoded: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
