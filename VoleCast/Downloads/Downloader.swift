import Foundation

enum DownloadEvent: Equatable, Sendable {
    /// The file is already where it was asked to go.
    case finished(String)
    case failed(String)
}

/// What fetches the files. `DownloadStore` keeps the books; this only moves
/// bytes, so the store can be tested without a network.
@MainActor
protocol Downloader: AnyObject {
    /// Delivered on the main actor.
    var onEvent: ((DownloadEvent) -> Void)? { get set }
    func start(key: String, from url: URL, to file: URL)
    func cancel(key: String)
    /// The keys still being fetched, which after a relaunch is whatever the
    /// session carried on with while the app was gone.
    func inFlight(_ completion: @escaping ([String]) -> Void)
}
