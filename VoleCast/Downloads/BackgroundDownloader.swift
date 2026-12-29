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
///
/// iOS is not asked to relaunch the app when downloads finish. Releasing that
/// relaunch's completion handler in a process that was started in the
/// background and is playing audio — a play from AirPods after the app was
/// killed — has been reported to get it terminated mid-episode (Apple forums
/// 838240). Without it, whatever finished while the app was gone is
/// delivered the next time this session is made, at launch, and
/// `DownloadStore` takes it from there.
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
        configuration.sessionSendsLaunchEvents = false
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
            // Every task, whatever its state. One that finished while the app
            // was gone reads as completed until its news is delivered, which
            // may well be after this answer; counted as lost, its download
            // would be forgotten and its file swept away as a stray.
            let keys = await session.allTasks.compactMap { Ticket($0.taskDescription)?.key }
            completion(keys)
        }
    }

    private func report(_ event: DownloadEvent) {
        onEvent?(event)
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
        // Delivered twice for one task, which has been seen: the first time
        // already moved the file, and there is nothing here to keep.
        guard FileManager.default.fileExists(atPath: location.path(percentEncoded: false)) else { return }
        if let response = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            Self.log.error("Download answered \(response.statusCode)")
            Task { @MainActor in self.report(.failed(ticket.key)) }
            return
        }
        let byteCount = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard DownloadRules.isAudio(mimeType: downloadTask.response?.mimeType, byteCount: byteCount) else {
            Self.log.error("Download was not audio: \(downloadTask.response?.mimeType ?? "no type"), \(byteCount) bytes")
            Task { @MainActor in self.report(.failed(ticket.key)) }
            return
        }
        let destination = directory.appending(path: ticket.file)
        do {
            // Replaced rather than deleted and moved, so a move that fails
            // leaves whatever was there before.
            if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: location)
            } else {
                try FileManager.default.moveItem(at: location, to: destination)
            }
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
