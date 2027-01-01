import AVFoundation
import OSLog

/// Plays episodes, streamed or from a downloaded file, with one long-lived
/// `AVPlayer` reused for every episode.
///
/// Reuse is deliberate: building a fresh `AVPlayer` per episode tears the
/// output route down and back up, which is audible and churns the audio
/// session. `replaceCurrentItem(with:)` does not.
///
/// Nothing is written to disk here. `AVURLAsset` uses CoreMedia's own HTTP
/// stack, which neither consults nor populates `AppURLSession`'s `URLCache`.
/// Downloads are fetched separately, by `BackgroundDownloader`, and this is
/// simply handed a `file://` URL for them.
@MainActor
final class AVPlayerAudioEngine: AudioPlayback {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "VoleCast",
        category: "playback"
    )

    /// Read-ahead once audio is flowing. Asking for this up front would instead
    /// slow down time-to-first-sound, which is the delay people actually
    /// notice, so it is applied only after playback starts.
    private static let forwardBuffer: TimeInterval = 60

    /// How long to sit in `waitingToPlayAtSpecifiedRate` before nudging the
    /// player. AVPlayer occasionally stays there after the network has come
    /// back, and one `play()` shakes it loose.
    private static let stallPatience: Duration = .seconds(20)

    var onEvent: ((PlaybackEvent) -> Void)?

    private(set) var position: TimeInterval = 0
    private(set) var duration: TimeInterval?
    /// Whether `duration` is the audio's own or still the feed's claim. Only
    /// the audio's bounds a seek: ad-inserted feeds understate their length,
    /// and a resume point past the claim is still in the audio.
    private var durationFromAudio = false

    private var player: AVPlayer?
    private let session = AudioSessionController()
    private let nowPlaying = NowPlayingCentre()
    private var loaded: PlayableEpisode?

    private var timeObserver: Any?
    /// Kept apart because they have different lifetimes: the player outlives
    /// every item, so swapping an item must not invalidate its observations.
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var itemTasks: [Task<Void, Never>] = []

    /// Whether we were playing when the system interrupted us.
    private var wasPlayingBeforeInterruption = false
    /// A drag can outrun the seeks it asks for, so only the newest survives.
    private var seekInFlight = false
    private var pendingSeek: TimeInterval?
    private var raisedBuffer = false
    private var stallWatchdog: Task<Void, Never>?
    /// Capped so a genuinely dead stream cannot become a retry loop.
    private var nudgesUsed = 0

    init() {
        session.onInterruption = { [weak self] began, resumable in
            self?.handleInterruption(began: began, resumable: resumable)
        }
        session.onRouteLost = { [weak self] in
            guard let self else { return }
            pause()
            onEvent?(.routeLost)
        }
        session.onMediaServicesReset = { [weak self] in
            self?.rebuildAfterReset()
        }

        nowPlaying.onPlay = { [weak self] in self?.play() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onSkip = { [weak self] delta in self?.skip(by: delta) }
        nowPlaying.onSeek = { [weak self] time in self?.seek(to: time) }
    }

    // MARK: - AudioPlayback

    func load(_ episode: PlayableEpisode) {
        // Tapping the same episode twice must not restart it. The same episode
        // from somewhere else is the player moving it onto its download, and
        // is loaded afresh, from the position it is handed.
        guard loaded?.id != episode.id || loaded?.audioURL != episode.audioURL else {
            play()
            return
        }

        loaded = episode
        position = episode.startAt
        duration = episode.feedDuration
        durationFromAudio = false
        onEvent?(.phase(.loading))

        var options: [String: Any] = [
            AVURLAssetPreferPreciseDurationAndTimingKey: false,
            AVURLAssetAllowsCellularAccessKey: true,
            // Low Data Mode. Leaving this false makes playback mysteriously
            // refuse for anyone who has it switched on.
            AVURLAssetAllowsConstrainedNetworkAccessKey: true,
        ]
        if let mimeType = episode.mimeType, !mimeType.isEmpty {
            options["AVURLAssetOutOfBandMIMETypeKey"] = mimeType
        }

        let asset = AVURLAsset(url: episode.audioURL, options: options)
        let item = AVPlayerItem(asset: asset)
        // Automatic to begin with; raised once audio is actually flowing.
        item.preferredForwardBufferDuration = 0

        let player = existingPlayer()
        player.replaceCurrentItem(with: item)
        observe(item)
        raisedBuffer = false

        // Before `play()`, which activates the session: populating afterwards
        // leaves the lock screen blank for the first few seconds.
        nowPlaying.describe(episode, position: position, duration: duration, isPlaying: false)

        if episode.startAt > 0 {
            seek(to: episode.startAt)
        }
        play()
    }

    func play() {
        guard let player, player.currentItem != nil else {
            // A play command for something never handed over — a steering
            // wheel or a lock screen acting on an episode that was restored
            // into the player at launch. Returning quietly would leave those
            // buttons dead, and this layer has no episode to load: only the
            // owner knows what it put in the player.
            onEvent?(.playRequested)
            return
        }
        session.activate()
        player.play()
    }

    func pause() {
        player?.pause()
        nowPlaying.updatePlayback(position: position, duration: duration, isPlaying: false)
        onEvent?(.phase(.paused))
    }

    func seek(to time: TimeInterval) {
        guard let player, player.currentItem != nil else { return }
        let bound = durationFromAudio ? duration : nil
        let clamped = max(0, min(time, bound ?? time))

        guard !seekInFlight else {
            pendingSeek = clamped
            return
        }
        seekInFlight = true

        // Never zero tolerance: a sample-accurate seek into a VBR MP3 with no
        // index forces a byte-range hunt and can re-fetch large spans.
        let tolerance = CMTime(seconds: 1, preferredTimescale: 600)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        position = clamped
        onEvent?(.time(clamped))
        nowPlaying.updatePlayback(
            position: clamped,
            duration: duration,
            isPlaying: player.timeControlStatus == .playing
        )

        // `Task { @MainActor }` rather than `assumeIsolated`: AVPlayer runs a
        // seek completion on an arbitrary queue, so asserting main isolation
        // here is a claim the runtime will eventually call a lie.
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.seekInFlight = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next)
                }
            }
        }
    }

    func skip(by delta: TimeInterval) {
        seek(to: position + delta)
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        clearItemObservations()
        loaded = nil
        position = 0
        duration = nil
        durationFromAudio = false
        cancelStallWatchdog()
        nowPlaying.clear()
        session.deactivate()
        onEvent?(.phase(.idle))
    }

    /// Must be called before the engine is released: a periodic time observer
    /// that outlives its player is a hard crash, and a `@MainActor deinit`
    /// cannot touch isolated state under Swift 6.
    func tearDown() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        cancelStallWatchdog()
        clearItemObservations()
        playerObservations.forEach { $0.invalidate() }
        playerObservations.removeAll()
        player?.replaceCurrentItem(with: nil)
        player = nil
        nowPlaying.tearDown()
        session.tearDown()
    }

    // MARK: - Player

    private func existingPlayer() -> AVPlayer {
        if let player { return player }

        let player = AVPlayer()
        // Let AVFoundation decide when it has enough buffered to start.
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        self.player = player

        // `assumeIsolated` is sound here, and only here, because the queue is
        // explicitly `.main` on the line above.
        let interval = CMTime(seconds: 1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.tick(time.seconds)
            }
        }

        playerObservations.append(
            player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.emitPhase() }
            }
        )
        return player
    }

    private func tick(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        position = seconds
        onEvent?(.time(seconds))
    }

    private func emitPhase() {
        guard let player else { return }
        switch player.timeControlStatus {
        case .playing:
            raiseBufferOnce()
            cancelStallWatchdog()
            nudgesUsed = 0
            nowPlaying.updatePlayback(position: position, duration: duration, isPlaying: true)
            onEvent?(.phase(.playing))
        case .paused:
            cancelStallWatchdog()
            nowPlaying.updatePlayback(position: position, duration: duration, isPlaying: false)
            onEvent?(.phase(loaded == nil ? .idle : .paused))
        case .waitingToPlayAtSpecifiedRate:
            if player.reasonForWaitingToPlay == .noItemToPlay {
                cancelStallWatchdog()
                onEvent?(.phase(.idle))
            } else {
                startStallWatchdog()
                onEvent?(.phase(.buffering))
            }
        @unknown default:
            break
        }
    }

    /// Raised only once audio is flowing, so it buys stall resistance without
    /// paying for it in startup latency.
    private func raiseBufferOnce() {
        guard !raisedBuffer, let item = player?.currentItem else { return }
        item.preferredForwardBufferDuration = Self.forwardBuffer
        raisedBuffer = true
    }

    // MARK: - Stalls

    private func startStallWatchdog() {
        guard stallWatchdog == nil, nudgesUsed < 2 else { return }
        stallWatchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.stallPatience)
            guard !Task.isCancelled, let self else { return }
            guard player?.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }

            nudgesUsed += 1
            Self.logger.notice("Still buffering after \(Self.stallPatience); nudging playback.")
            stallWatchdog = nil
            player?.play()
        }
    }

    private func cancelStallWatchdog() {
        stallWatchdog?.cancel()
        stallWatchdog = nil
    }

    // MARK: - Item observation

    private func observe(_ item: AVPlayerItem) {
        clearItemObservations()

        itemObservations.append(
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self else { return }
                    switch item.status {
                    case .readyToPlay: self.resolveDuration(of: item)
                    case .failed: self.emitFailure(item.error)
                    default: break
                    }
                }
            }
        )

        itemTasks.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: AVPlayerItem.didPlayToEndTimeNotification, object: item
            ) {
                guard let self else { return }
                self.onEvent?(.reachedEnd)
            }
        })

        itemTasks.append(Task { [weak self] in
            for await note in NotificationCenter.default.notifications(
                named: AVPlayerItem.failedToPlayToEndTimeNotification, object: item
            ) {
                guard let self else { return }
                self.emitFailure(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
            }
        })
    }

    private func resolveDuration(of item: AVPlayerItem) {
        let resolved = item.duration
        guard resolved.isNumeric, !resolved.isIndefinite else { return }
        let seconds = resolved.seconds
        guard seconds.isFinite, seconds > 0 else { return }
        duration = seconds
        durationFromAudio = true
        onEvent?(.duration(seconds))
        nowPlaying.updatePlayback(
            position: position,
            duration: seconds,
            isPlaying: player?.timeControlStatus == .playing
        )
    }

    private func emitFailure(_ error: Error?) {
        let mapped: PlaybackError
        switch error {
        case let urlError as URLError where urlError.code == .notConnectedToInternet:
            mapped = .offline
        case let error?:
            mapped = .failed(error.localizedDescription)
        case nil:
            mapped = .unplayable
        }
        Self.logger.error("Playback failed: \(String(describing: error))")
        onEvent?(.phase(.failed(mapped)))
    }

    private func clearItemObservations() {
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        itemTasks.forEach { $0.cancel() }
        itemTasks.removeAll()
    }

    // MARK: - Interruptions

    private func handleInterruption(began: Bool, resumable: Bool) {
        if began {
            wasPlayingBeforeInterruption = player?.timeControlStatus == .playing
            player?.pause()
            onEvent?(.interrupted(resumable: wasPlayingBeforeInterruption))
            onEvent?(.phase(.paused))
        } else if resumable, wasPlayingBeforeInterruption {
            session.activate()
            play()
        }
    }

    private func rebuildAfterReset() {
        guard let episode = loaded else { return }
        let resumeAt = position
        clearItemObservations()
        player = nil
        loaded = nil
        var restarted = episode
        restarted = PlayableEpisode(
            id: episode.id,
            audioURL: episode.audioURL,
            mimeType: episode.mimeType,
            title: episode.title,
            showTitle: episode.showTitle,
            artworkURL: episode.artworkURL,
            feedDuration: episode.feedDuration,
            startAt: resumeAt
        )
        load(restarted)
    }
}
