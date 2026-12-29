import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The rules behind a downloaded episode: what its file is called, and when it
/// goes.
///
/// Downloads are for taking a few episodes onto a flight, not a library, so
/// each one deletes itself a month after it was made, played or not.
enum DownloadRules {
    static let lifetime: TimeInterval = 30 * 24 * 3600

    /// Named by a hash of the episode's key, because a guid is often a URL and
    /// the key holds a separator besides. The extension is kept, since
    /// AVFoundation goes by it to tell what a local file holds.
    static func fileName(for key: String, audioURL: URL, mimeType: String?) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let stem = digest.map { String(format: "%02x", $0) }.joined()
        return "\(stem).\(fileExtension(audioURL: audioURL, mimeType: mimeType))"
    }

    static func isExpired(downloadedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(downloadedAt) >= lifetime
    }

    /// Never the episode in the player: deleting its file would break it the
    /// next time the engine rebuilds its item. It goes on a later pass.
    static func expired(in manifest: [String: Date], now: Date, sparing loadedKey: String?) -> [String] {
        manifest
            .filter { $0.key != loadedKey && isExpired(downloadedAt: $0.value, now: now) }
            .map(\.key)
            .sorted()
    }

    /// What to fetch. iOS refuses plain http outright, and most hosts listed
    /// as http serve https too, so that is the only chance it has.
    static func fetchURL(for audioURL: URL) -> URL {
        guard audioURL.scheme?.lowercased() == "http",
              var components = URLComponents(url: audioURL, resolvingAgainstBaseURL: false)
        else { return audioURL }
        components.scheme = "https"
        return components.url ?? audioURL
    }

    /// Whether what arrived can be an episode. A dead enclosure is often
    /// answered with the show's homepage and a 200, and kept, that would be a
    /// "downloaded" episode that never plays. Anything not plainly text is
    /// given the benefit of the doubt: hosts label audio every which way.
    static func isAudio(mimeType: String?, byteCount: Int64) -> Bool {
        guard byteCount > 0 else { return false }
        guard let mimeType, let type = UTType(mimeType: mimeType) else { return true }
        return !type.conforms(to: .text)
    }

    private static func fileExtension(audioURL: URL, mimeType: String?) -> String {
        let fromPath = audioURL.pathExtension.lowercased()
        if !fromPath.isEmpty, fromPath.count <= 5, fromPath.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return fromPath
        }
        if let mimeType, let type = UTType(mimeType: mimeType), let preferred = type.preferredFilenameExtension {
            return preferred
        }
        return "mp3"
    }
}
