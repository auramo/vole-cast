import Foundation

/// The episodes kept on this phone, and the files they are kept in.
///
/// Deliberately not in SwiftData: every model property syncs through CloudKit,
/// and a download is about this one phone. A file on one device means nothing
/// on another, so the state lives beside the files themselves — a manifest in
/// the same directory — and the directory is kept out of iCloud backups too.
///
/// Episodes are known here only by their key, `Episode.playableID`, so the
/// store needs no context and can never read a deleted model.
@MainActor
@Observable
final class DownloadStore {
    enum State: Equatable {
        case none
        case downloading
        case downloaded
    }

    static let manifestName = "manifest.json"

    /// A download that did not make it, by the episode's title, so the
    /// listener hears about it before boarding rather than on the plane.
    struct Failure: Equatable {
        let key: String
        let title: String?
    }

    /// What the manifest holds for one episode. No `downloadedAt` means the
    /// download was asked for and has not been seen to land.
    private struct Entry: Codable {
        var file: String
        var downloadedAt: Date?
        /// For telling the listener which one failed. Optional, so manifests
        /// from before it still decode.
        var title: String?
    }

    private let directory: URL
    private let downloader: any Downloader
    private let now: () -> Date
    private var entries: [String: Entry] = [:]
    /// Asked for since launch, which the session's late answer about what it
    /// carried over from before cannot speak for.
    private var startedSinceLaunch: Set<String> = []

    private(set) var failure: Failure?

    /// Called with an episode's key when its file lands, so the player can
    /// move an episode it is already playing onto it.
    var onLanded: ((String) -> Void)?

    init(directory: URL, downloader: any Downloader, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.downloader = downloader
        self.now = now
        downloader.onEvent = { [weak self] event in self?.handle(event) }
        prepareDirectory()
        entries = readManifest()
        reconcile()
    }

    func state(for key: String) -> State {
        switch entries[key]?.downloadedAt {
        case .some: .downloaded
        case .none: entries[key] == nil ? .none : .downloading
        }
    }

    /// The file to play instead of the enclosure, once it has landed. Checked
    /// on disk, because a file gone missing would fail even with a network,
    /// where the enclosure would still have played.
    func localURL(for key: String) -> URL? {
        guard let entry = entries[key], entry.downloadedAt != nil else { return nil }
        let file = directory.appending(path: entry.file)
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return nil }
        return file
    }

    func start(key: String, audioURL: URL, mimeType: String?, title: String? = nil) {
        guard entries[key] == nil else { return }
        let file = DownloadRules.fileName(for: key, audioURL: audioURL, mimeType: mimeType)
        entries[key] = Entry(file: file, title: title)
        startedSinceLaunch.insert(key)
        writeManifest()
        downloader.start(
            key: key,
            from: DownloadRules.fetchURL(for: audioURL),
            to: directory.appending(path: file)
        )
    }

    func dismissFailure() {
        failure = nil
    }

    func cancel(key: String) {
        guard state(for: key) == .downloading else { return }
        downloader.cancel(key: key)
        forget(key)
    }

    func remove(key: String) {
        guard state(for: key) == .downloaded else { return }
        forget(key)
    }

    /// Everything a show had here, for when it is unsubscribed: once its
    /// episodes are gone, nothing could reach these files to remove them.
    func remove(keys: [String]) {
        for key in keys {
            switch state(for: key) {
            case .downloading: cancel(key: key)
            case .downloaded: remove(key: key)
            case .none: break
            }
        }
    }

    /// A month after landing, whether played or not. `loadedKey` is the
    /// episode in the player, whose file is left for a later pass.
    func removeExpired(sparing loadedKey: String?) {
        let landed = entries.compactMapValues(\.downloadedAt)
        for key in DownloadRules.expired(in: landed, now: now(), sparing: loadedKey) {
            forget(key)
        }
    }

    // MARK: - Session events

    private func handle(_ event: DownloadEvent) {
        switch event {
        case let .finished(key):
            guard entries[key] != nil else { return }
            entries[key]?.downloadedAt = now()
            writeManifest()
            onLanded?(key)
        case let .failed(key):
            guard state(for: key) == .downloading else { return }
            failure = Failure(key: key, title: entries[key]?.title)
            forget(key)
        }
    }

    // MARK: - Disk

    private func forget(_ key: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        try? FileManager.default.removeItem(at: directory.appending(path: entry.file))
        writeManifest()
    }

    /// Brings the manifest and the directory back into agreement after a
    /// launch: the session may have finished, lost or kept going with
    /// downloads while the app was gone.
    private func reconcile() {
        let present = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [])
        let stamp = now()
        for (key, entry) in entries where !present.contains(entry.file) {
            // A file that has gone was either removed outside the app or never
            // arrived. Pending ones wait to hear from the session below.
            if entry.downloadedAt != nil { entries[key] = nil }
        }
        for (key, entry) in entries where entry.downloadedAt == nil && present.contains(entry.file) {
            entries[key]?.downloadedAt = stamp
        }
        let known = Set(entries.values.map(\.file)).union([Self.manifestName])
        for stray in present.subtracting(known) {
            try? FileManager.default.removeItem(at: directory.appending(path: stray))
        }
        writeManifest()

        // Only what was pending at launch can have been lost: the session
        // answers late, and a download asked for meanwhile is simply new.
        let pendingAtLaunch = Set(entries.filter { $0.value.downloadedAt == nil }.keys)
        guard !pendingAtLaunch.isEmpty else { return }
        downloader.inFlight { [weak self] running in
            guard let self else { return }
            let lost = pendingAtLaunch
                .subtracting(running)
                .subtracting(startedSinceLaunch)
                .filter { state(for: $0) == .downloading }
            guard !lost.isEmpty else { return }
            for key in lost { entries[key] = nil }
            writeManifest()
        }
    }

    private func prepareDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    private var manifestURL: URL { directory.appending(path: Self.manifestName) }

    private func readManifest() -> [String: Entry] {
        guard let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return entries
    }

    private func writeManifest() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}
