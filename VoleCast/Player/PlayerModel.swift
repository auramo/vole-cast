import Foundation
import SwiftData

/// What the player screens bind to, and the only place that knows both an
/// `Episode` and the engine.
///
/// `Playback/` deliberately can't see SwiftData, so translating a stored
/// episode into a `PlayableEpisode` happens here. The live model is held only
/// as a `PersistentIdentifier` alongside a snapshot: unsubscribing cascades
/// episodes away, and reading a deleted `@Model` traps.
@MainActor
@Observable
final class PlayerModel {
    private let playback: any AudioPlayback
    private let context: ModelContext

    /// The snapshot being played. Safe to read after the store has deleted the
    /// episode it came from.
    private(set) var current: PlayableEpisode?
    private(set) var phase: PlaybackPhase = .idle
    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval?
    private(set) var error: PlaybackError?

    /// Whether the full player is showing. Owned here so any screen can raise
    /// it and it survives a tab change.
    var isExpanded = false

    private var currentID: PersistentIdentifier?
    /// The position last written to the store, so ticks can be thinned against
    /// it rather than writing on every one.
    private var lastWritten: TimeInterval = 0
    /// Set when an episode finishes. The player still sits at the duration
    /// afterwards, so without this a later forced write — a backgrounding, a
    /// stop — would put that duration back on an episode whose position
    /// `markPlayed` had just zeroed, leaving it finished *and* part-played.
    private var reachedEnd = false
    /// Whether this load has already been recorded as started. `.playing` is
    /// re-emitted on every resume, and stamping again would shuffle the
    /// listening history every time someone paused.
    private var stampedStart = false
    /// True for an episode restored into the bar at launch: it is on screen,
    /// but the engine has never been given it. Playing has to hand it over
    /// rather than just asking for a rate change.
    private var needsLoad = false
    /// Whether the engine was handed a downloaded file rather than the
    /// enclosure.
    private var playingFromFile = false
    /// The download landed under an episode loaded as a stream, while it was
    /// not playing. Starting the stream again would leave the file unused,
    /// and a flight with it, so the next play moves onto the file instead.
    private var fileWaiting = false

    var isPlaying: Bool { phase == .playing }
    var isBuffering: Bool { phase.isBusy }

    /// How far through, 0...1, for the mini-bar's hairline.
    var fraction: Double {
        guard let duration, duration > 0, position.isFinite else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    /// A downloaded episode's file, by `Episode.playableID`. Asked each time
    /// the engine is handed an episode rather than when it is snapshotted, so
    /// an episode restored at launch and downloaded since still finds it.
    private let localFile: (String) -> URL?

    init(
        playback: any AudioPlayback,
        context: ModelContext,
        localFile: @escaping (String) -> URL? = { _ in nil }
    ) {
        self.playback = playback
        self.context = context
        self.localFile = localFile
        self.playback.onEvent = { [weak self] event in
            self?.handle(event)
        }
    }

    // MARK: - Restoring

    /// Puts the most recently played episode back in the player, paused.
    ///
    /// `PlayerModel` lives only as long as the process, and a paused app in the
    /// background gets suspended and then terminated — a couple of hours is
    /// plenty. Without this the mini-player simply vanishes overnight, taking
    /// the one obvious route back to a half-finished episode with it.
    ///
    /// Nothing is handed to the engine here: the app has just launched, quite
    /// possibly in someone's pocket, and restoring must not make a sound.
    ///
    /// A finished episode is the exception, and the player stays empty. There
    /// is nothing to come back to, and it deliberately doesn't reach further
    /// back for an older unfinished one: the last thing you did was finish
    /// something, so nothing is waiting for you.
    func restoreLastPlayed() {
        guard current == nil else { return }
        guard let episode = try? context.fetch(ListeningHistory.descriptor(limit: 1)).first,
              !episode.isPlayed,
              let playable = snapshot(of: episode)
        else { return }

        currentID = episode.persistentModelID
        heldEpisode = episode
        current = playable
        position = playable.startAt
        duration = playable.feedDuration
        lastWritten = playable.startAt
        phase = .paused
        needsLoad = true
        fileWaiting = false
    }

    // MARK: - Intent

    func isCurrent(_ episode: Episode) -> Bool {
        currentID == episode.persistentModelID
    }

    /// What the row and bar buttons call: start this episode, or pause and
    /// resume it if it is the one already loaded.
    func toggle(_ episode: Episode) {
        guard isCurrent(episode) else {
            play(episode)
            return
        }
        // Finished, so the row is offering a replay. `load` ignores the episode
        // it already has, which is why this seeks rather than playing it anew.
        if reachedEnd {
            seek(to: 0)
            resume()
            return
        }
        if isPlaying { playback.pause() } else { resume() }
    }

    func play(_ episode: Episode) {
        guard let playable = snapshot(of: episode) else { return }
        // Forced: whatever was playing keeps exactly where it got to, even if
        // that is less than `writeInterval` in. Switching away after a few
        // seconds used to discard those seconds entirely.
        settle()
        error = nil
        currentID = episode.persistentModelID
        heldEpisode = episode
        current = playable
        position = playable.startAt
        duration = playable.feedDuration
        lastWritten = playable.startAt
        stampedStart = false
        reachedEnd = false
        needsLoad = false
        fileWaiting = false
        hand(playable)
    }

    /// Acts on whatever is loaded. The bar has only the snapshot, not an
    /// `Episode`, so its controls come through here.
    func resume() {
        guard let current else { return }
        guard !needsLoad else {
            // Restored but never loaded. Start it where the bar says it is,
            // which a scrub may have moved since launch.
            needsLoad = false
            hand(current.starting(at: position))
            return
        }
        guard !fileWaiting else {
            moveOntoFile()
            return
        }
        playback.play()
    }

    /// The download of an episode landed. If it is the one loaded as a
    /// stream, it moves onto the file: straight away while playing, so the
    /// buffer running out over the sea does not stop it, or on the next play
    /// if paused, which must not start playing by itself.
    func downloadLanded(key: String) {
        guard let current, current.id == key, !playingFromFile else { return }
        // Not yet handed over, so the file is picked up when it is.
        guard !needsLoad else { return }
        if isPlaying || isBuffering {
            moveOntoFile()
        } else {
            fileWaiting = true
        }
    }

    private func moveOntoFile() {
        guard let current else { return }
        fileWaiting = false
        hand(current.starting(at: position))
    }

    func pause() {
        guard current != nil else { return }
        playback.pause()
        settle()
    }

    func seek(to time: TimeInterval) {
        guard current != nil else { return }
        let target = min(max(time, 0), duration ?? time)
        // Scrubbing away from the end is a deliberate "play me that again", so
        // recording resumes. Position is set here rather than waiting for the
        // engine's tick, so the write below records where we are going.
        reachedEnd = false
        if !PlaybackProgress.isNearEnd(position: target, duration: duration),
           let episode = liveEpisode(), episode.isPlayed {
            PlaybackProgress.markReplaying(episode, in: context)
        }
        position = target
        // Nothing to seek in the engine yet; `resume` will start here instead.
        if !needsLoad { playback.seek(to: target) }
        writePosition(force: true)
    }

    func skip(by delta: TimeInterval) {
        guard current != nil else { return }
        playback.skip(by: delta)
    }

    /// Called before a show is unsubscribed, because the cascade delete is
    /// about to destroy the episode being played.
    func stopIfPlaying(from podcast: Podcast) {
        guard let currentID,
              let episodes = podcast.episodes,
              episodes.contains(where: { $0.persistentModelID == currentID })
        else { return }
        stop()
    }

    func stop() {
        writePosition(force: true)
        playback.stop()
        current = nil
        currentID = nil
        heldEpisode = nil
        fileWaiting = false
        playingFromFile = false
        position = 0
        duration = nil
        phase = .idle
    }

    // MARK: - Engine events

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case let .phase(phase):
            self.phase = phase
            if case let .failed(error) = phase { self.error = error }
            // `.playing` means audio is genuinely flowing, so an episode whose
            // enclosure is dead never enters the history.
            if phase == .playing {
                stampStart()
                noteReplay()
                // Started from the lock screen or a steering wheel, which
                // reach the engine directly, on the stream it still had.
                if fileWaiting { moveOntoFile() }
            }
        case let .time(seconds):
            position = seconds
            writePosition()
        case let .duration(seconds):
            // The asset's answer beats the feed's claim.
            duration = seconds
        case .reachedEnd:
            phase = .paused
            position = duration ?? position
            finish()
        case .playRequested:
            // Only ever meaningful for an episode restored into the bar and
            // never handed over. Anything else is a play command for audio the
            // engine should already have, and answering it with `resume` —
            // which calls `play` — would be a loop.
            guard needsLoad else { break }
            resume()
        case .interrupted:
            phase = .paused
            settle()
            PlaybackProgress.flush(in: context)
        case .routeLost:
            phase = .paused
            settle()
        }
    }

    // MARK: - Persistence

    /// Called on every tick, but only writes when the position has actually
    /// moved far enough — or when the moment itself matters.
    private func writePosition(force: Bool = false) {
        guard current != nil else { return }
        // Nothing left to record: the episode finished, and `markPlayed` has
        // already put both fields where they belong.
        guard !reachedEnd else { return }
        guard force || PlaybackProgress.shouldWrite(position: position, lastWritten: lastWritten)
        else { return }
        guard let episode = liveEpisode() else { return }

        PlaybackProgress.record(position: position, for: episode, in: context)
        lastWritten = position
    }

    /// Records where the listener has stopped, which is finishing if they
    /// stopped close enough to the end.
    ///
    /// If playback then carries on after all, nothing is lost: the real end
    /// arrives and finishes it again.
    private func settle() {
        guard current != nil, !reachedEnd else { return }
        if PlaybackProgress.isNearEnd(position: position, duration: duration) {
            finish()
        } else {
            writePosition(force: true)
        }
    }

    /// Saved straight away, because an episode ending with the phone locked
    /// is followed by the app being suspended.
    private func finish() {
        if let episode = liveEpisode() {
            PlaybackProgress.markPlayed(episode, in: context)
            PlaybackProgress.flush(in: context)
        }
        lastWritten = 0
        reachedEnd = true
    }

    /// Records this episode as listened to, once per load.
    private func stampStart() {
        guard !stampedStart, let episode = liveEpisode() else { return }
        PlaybackProgress.markStarted(episode, in: context)
        stampedStart = true
    }

    /// Audio flowing means this is no longer a finished episode, whichever
    /// way it was started again.
    ///
    /// Except at the very end, where a play command from the lock screen has
    /// nothing left to play.
    private func noteReplay() {
        if let duration, position >= duration { return }
        reachedEnd = false
        if let episode = liveEpisode(), episode.isPlayed {
            PlaybackProgress.markReplaying(episode, in: context)
        }
    }

    /// Writes whatever is pending and saves. For the scene leaving `.active`,
    /// where autosave can no longer be relied on.
    ///
    /// Only a paused episode can finish here. One still playing is about to
    /// reach its real end, and a pause from the lock screen arrives as nothing
    /// more than a phase change, so this is the first chance to act on it.
    func flush() {
        if phase == .paused { settle() } else { writePosition(force: true) }
        PlaybackProgress.flush(in: context)
    }

    /// The stored episode being played, when it still exists.
    ///
    /// The player itself holds only a snapshot, which is what lets the bar
    /// survive the episode being deleted. Opening the episode's own screen
    /// needs the model back.
    var currentEpisode: Episode? { liveEpisode() }

    /// Keeps the episode being played alive. Never read — `liveEpisode` asks
    /// the context, not this.
    ///
    /// A `ModelContext` registers its models weakly, so an episode nothing
    /// else holds is deregistered and the lookup below comes back empty. On
    /// the phone that never showed: a screen's `@Query` holds its results for
    /// as long as it is on screen. The car fetches a list, builds rows from
    /// identifiers and lets the episodes go, and an app launched straight into
    /// CarPlay has no screen holding anything — so every write was skipped in
    /// silence, and a drive recorded nothing at all.
    private var heldEpisode: Episode?

    /// Nil once the episode has been deleted, so nothing reads a dead model.
    ///
    /// Still asked of the context rather than answered from `heldEpisode`:
    /// holding a model does not stop it being deleted, and a deleted one is
    /// deregistered while the reference to it lives on. `registeredModel` and
    /// not `model(for:)` for the older reason — the latter fetches, and for a
    /// row that is gone it hands back a fault rather than nothing, so a
    /// deleted episode would come back looking alive.
    private func liveEpisode() -> Episode? {
        guard let currentID else { return nil }
        guard let episode = context.registeredModel(for: currentID) as Episode?,
              !episode.isDeleted
        else { return nil }
        return episode
    }

    // MARK: - Translation

    /// The snapshot keeps the enclosure, so `current` always says where the
    /// episode really lives; only what the engine is handed points at a file.
    private func fromDisk(_ playable: PlayableEpisode) -> PlayableEpisode {
        guard let file = localFile(playable.id) else { return playable }
        return playable.playing(from: file)
    }

    private func hand(_ playable: PlayableEpisode) {
        let loading = fromDisk(playable)
        playingFromFile = loading.audioURL.isFileURL
        playback.load(loading)
    }

    private func snapshot(of episode: Episode) -> PlayableEpisode? {
        guard let url = URL(string: episode.audioURL), url.host() != nil else { return nil }
        return PlayableEpisode(
            id: episode.playableID,
            audioURL: url,
            mimeType: episode.audioMIMEType,
            title: episode.title,
            showTitle: episode.podcast?.title ?? "",
            artworkURL: (episode.artworkURL ?? episode.podcast?.artworkURL)
                .flatMap(URL.init(string:)),
            feedDuration: episode.duration,
            startAt: PlaybackProgress.resumePosition(
                stored: episode.playbackPosition,
                duration: episode.duration,
                isPlayed: episode.isPlayed
            )
        )
    }
}
