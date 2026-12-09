// swiftlint:disable file_length
import Foundation
import AVFoundation
import Observation
import os

@Observable
@MainActor
final class AudioPlayer: BitrateSource { // swiftlint:disable:this type_body_length
    private enum Keys {
        static let volume = "volume"
        static let balance = "balance"
    }

    // MARK: - Engine Controller (owns AVAudioEngine, playerNode, graph wiring, stream bridge)
    @ObservationIgnored private var engine: AudioEngineController!

    // MARK: - Extracted Controllers
    private let equalizer = EqualizerController()
    private let visualizerPipeline = VisualizerPipeline()

    // MARK: - Video-tap balance fanout
    // `AudioPlayer` owns balance state; on change it fans out to the engine balance
    // node (the didSet) and to any registered video-tap Context's `balance` atomic.
    // Separate registry from `EqualizerController`'s (two canonical owners).
    @ObservationIgnored private var registeredVideoTapContexts: [WeakBox<VideoTapContext>] = []

    /// Legacy toggle - derives from AppSettings.visualizerMode (forwarded to pipeline)
    var useSpectrumVisualizer: Bool {
        get { AppSettings.instance().visualizerMode == .spectrum }
        set {
            AppSettings.instance().visualizerMode = newValue ? .spectrum : .none
            visualizerPipeline.useSpectrum = newValue
        }
    }

    // MARK: - Playback State

    private(set) var playbackState: PlaybackState = .idle
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false
    @ObservationIgnored private var currentSeekID: UUID = UUID()
    @ObservationIgnored private var isHandlingCompletion = false
    @ObservationIgnored private var seekGuardActive = false
    @ObservationIgnored private var playlistGeneration: UInt64 = 0
    @ObservationIgnored private var metadataRequests: [UUID: TrackMetadataRequest] = [:]

    private struct TrackMetadataRequest {
        enum Kind {
            case initial(URL)
            case edit
            case rebuild
        }

        let id = UUID()
        let kind: Kind

        var pendingURL: URL? {
            if case .initial(let url) = kind { return url }
            return nil
        }

    }

    /// Snapshot captured by the engine config observer's onWill callback,
    /// consumed by the matching onDid callback. Carries the pre-rewire state
    /// AudioPlayer needs to decide whether to resume after the route change.
    /// nil except during the ~150 ms gap between will and did.
    @ObservationIgnored private var pendingReconfigureSnapshot: PreReconfigureSnapshot?

    /// CUE slices currently covered by a single scheduled segment, in playback order.
    /// The scheduled segment spans from `runSlices.first.cueSlice.startTime` to
    /// `runSlices.last.cueSlice.endTime`, which lets the MP3 / AAC decoder run
    /// uninterrupted across slice boundaries (separate `scheduleSegment` calls
    /// snap to compressed-frame boundaries and lose up to ~26ms of audio per
    /// transition for MP3 — exactly the sub-second cut a "gapless" CUE album
    /// would otherwise suffer). The progress callback compares the engine's
    /// absolute time against each slice's bounds and virtually advances state
    /// when it crosses one, so each slice's seek bar, "now playing", and
    /// `currentTrack` update without touching the player.
    @ObservationIgnored private var runSlices: [Track] = []
    var currentTrackURL: URL?
    var currentTitle: String = "No Track Loaded"
    var currentDuration: Double = 0.0
    var currentTime: Double = 0.0 {
        didSet { exactCurrentTime = currentTime }
    }
    /// `currentTime` before `publishPlaybackTime` drops sub-second updates.
    @ObservationIgnored private var exactCurrentTime: Double = 0.0
    var playbackProgress: Double = 0.0

    // MARK: - Stream Bridge State (observable, updated via engine callback)
    private(set) var isBridgeActive: Bool = false

    /// True when the audio engine is running AND producing audio output.
    var isEngineRendering: Bool { engine.isEngineRunning && (isPlaying || isBridgeActive) }

    /// Whether the visualizer should be live — true for engine-rendered audio AND
    /// for video playback (the video-tap producer feeds the same `VisualizerFeed`).
    /// Routes the UI consumers (`spectrumBands`, `snapshotButterchurnFrame`,
    /// `VisualizerView`) so spectrum + Butterchurn animate for video too.
    var isVisualizerRendering: Bool {
        isEngineRendering || (currentMediaType == .video && videoPlaybackController.isPlaying)
    }

    /// Audio volume (0.0-1.0 linear amplitude).
    ///
    /// Persistence is **call-site-driven** — call `commitVolumeToDefaults()`
    /// (or `PlaybackCoordinator.commitVolume()`) at gesture-end. The setter
    /// only propagates to audio backends; writing `UserDefaults` per gesture
    /// tick was shown to starve the main thread.
    var volume: Float = 0.75 {
        didSet {
            engine?.setVolume(volume)
            videoPlaybackController.volume = volume
        }
    }
    /// Audio balance (-1.0 left to 1.0 right).
    ///
    /// Persistence is call-site-driven — see `commitBalanceToDefaults()` /
    /// `PlaybackCoordinator.commitBalance()`.
    var balance: Float = 0.0 {
        didSet {
            engine?.setBalance(balance)
            fanOutBalanceToVideoTaps()
        }
    }

    /// Register a video-tap Context for balance fanout (separate registry from the
    /// EQ controller's) and immediately push the current balance. `internal` for the
    /// balance-fanout test seam (mirrors `EqualizerController.register…`).
    func registerVideoTapContextForBalance(_ context: VideoTapContext) {
        registeredVideoTapContexts.removeAll { $0.value == nil || $0.value === context }
        registeredVideoTapContexts.append(WeakBox(context))
        context.balance.store(balance.bitPattern, ordering: .relaxed)
    }

    func unregisterVideoTapContextForBalance(_ context: VideoTapContext) {
        registeredVideoTapContexts.removeAll { $0.value == nil || $0.value === context }
    }

    /// Fan the current balance out to every live registered Context's atomic.
    private func fanOutBalanceToVideoTaps() {
        guard !registeredVideoTapContexts.isEmpty else { return } // fast path: audio-only
        registeredVideoTapContexts.removeAll { $0.value == nil }
        let bits = balance.bitPattern
        for box in registeredVideoTapContexts {
            box.value?.balance.store(bits, ordering: .relaxed)
        }
    }

    /// Commit the current `volume` to `UserDefaults`.
    /// Approved callers: `PlaybackCoordinator.commitVolume()`.
    internal func commitVolumeToDefaults() {
        UITestSupport.defaults.set(volume, forKey: Keys.volume)
    }

    /// Commit the current `balance` to `UserDefaults`.
    /// Approved callers:
    /// `PlaybackCoordinator.commitBalance()`.
    internal func commitBalanceToDefaults() {
        UITestSupport.defaults.set(balance, forKey: Keys.balance)
    }

    // MARK: - Playlist (extracted to PlaylistController)

    let playlistController = PlaylistController()
    var playlist: [Track] { playlistController.playlist }
    var playlistPosition: Int? { playlistController.currentPosition }
    var playlistCount: Int { playlistController.count }
    var currentTrack: Track?
    var onTrackMetadataUpdate: ((Track) -> Void)?
    var onPlaylistAdvanceRequest: ((Track) -> Void)?
    var onPlaybackFinished: (() -> Void)?
    /// Fired once at the end of an engine reconfigure burst, after AudioPlayer
    /// has re-applied volume/balance and rescheduled local-file playback.
    /// PlaybackCoordinator hooks this to refresh the stream-decode thread's
    /// audio IO workgroup, since the post-reconfigure outputNode may live on
    /// a different audio HAL device with a different real-time workgroup.
    var onEngineReconfigured: (() -> Void)?
    var shuffleEnabled: Bool {
        get { playlistController.shuffleEnabled }
        set { playlistController.shuffleEnabled = newValue }
    }

    // MARK: - Video (extracted to VideoPlaybackController)

    let videoPlaybackController = VideoPlaybackController()
    var currentMediaType: MediaType = .audio
    var videoPlayer: AVPlayer? { videoPlaybackController.player }
    var videoMetadataString: String { videoPlaybackController.metadataString }

    enum MediaType {
        case audio
        case video
    }

    // MARK: - Video Tap (in-place DSP on AVPlayer audio path)

    /// One-tap-per-AVPlayerItem. Owned by the `AVPlayerItem`'s
    /// `audioMix`, which is set ONCE during item construction (see
    /// `startVideoLoad` + `VideoPlaybackController.loadVideo`). The
    /// reference held here exists for diagnostics + EQ/balance fanout
    /// registration; it does not control the tap's lifetime.
    @ObservationIgnored private var videoTapContext: VideoTapContext?

    /// Monotonic counter used to invalidate in-flight video-load Tasks.
    /// Bumped on every new video play, video→audio switch, or stop.
    /// Stale Tasks observe the bump after their async work completes
    /// and bail out before the new player is constructed.
    @ObservationIgnored private var videoLoadGeneration: UInt64 = 0

    /// Handle to the currently-running video-load Task. Cancelled when
    /// a newer video load supersedes it. Cancellation is advisory —
    /// `AVURLAsset.loadTracks` does not respect it; the generation
    /// counter is the load-bearing staleness signal.
    @ObservationIgnored private var inFlightVideoLoadTask: Task<Void, Never>?

    /// Pause the video player (if currently playing) and detach the tap
    /// from the current item. Pause-before-detach honours the
    /// "`audioMix` not mutated during playback" — `audioMix = nil` is a
    /// mutation, so the player must be quiesced first.
    private func pauseAndDetachVideoTapIfNeeded() {
        guard let context = videoTapContext else { return }
        if let item = videoPlaybackController.player?.currentItem {
            if videoPlaybackController.isPlaying {
                videoPlaybackController.pause()
            }
            VideoTap.detach(from: item)
        }
        equalizer.unregisterVideoTapContext(context)
        unregisterVideoTapContextForBalance(context)
        if videoTapContext === context {
            videoTapContext = nil
        }
    }

    /// Cancel any in-flight load and bump the generation so its Task
    /// bails out at the next staleness check.
    private func invalidateInFlightVideoLoad() {
        inFlightVideoLoadTask?.cancel()
        inFlightVideoLoadTask = nil
        videoLoadGeneration &+= 1
    }

    /// Begin loading a video URL. The actual asset load + AVPlayer
    /// construction happens inside an async Task so the tap's
    /// `MTAudioProcessingTap` can be installed on the `AVPlayerItem`
    /// at construction time, not after `play()` has
    /// already started.
    ///
    /// Concurrency contract:
    ///  - Each call increments `videoLoadGeneration` and stores a fresh
    ///    Task in `inFlightVideoLoadTask`.
    ///  - The `audioMixBuilder` closure rechecks the generation after
    ///    its `await asset.loadTracks(...)` so a superseded load cannot
    ///    install a tap on a stale player item.
    ///  - The post-`loadVideo` guard skips `play()` when the load is
    ///    stale.
    private func startVideoLoad(track: Track) {
        // `invalidateInFlightVideoLoad` already retires the previous
        // generation (cancel + bump). The new generation is whatever it
        // produced; no second bump needed.
        invalidateInFlightVideoLoad()
        let gen = videoLoadGeneration
        let url = track.url

        inFlightVideoLoadTask = Task { @MainActor [weak self] in
            guard let self, gen == self.videoLoadGeneration else { return }

            await self.videoPlaybackController.loadVideo(
                url: url,
                autoPlay: false,
                audioMixBuilder: { [weak self] asset in
                    guard let self, gen == self.videoLoadGeneration else { return nil }
                    do {
                        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                        guard gen == self.videoLoadGeneration else { return nil }
                        guard let audioTrack = audioTracks.first else { return nil }
                        let preferredFormat = await VideoTap.preferredProcessingFormat(for: audioTrack)
                        guard gen == self.videoLoadGeneration else { return nil }
                        let context = VideoTapContext(feed: self.visualizerPipeline.sharedFeed)
                        let mix = try VideoTap.buildAudioMix(
                            audioTrack: audioTrack, context: context, preferredFormat: preferredFormat)
                        // Store the Context only after buildAudioMix has
                        // succeeded — a thrown `createFailed` here would
                        // otherwise leave a phantom Context in the field.
                        self.videoTapContext = context
                        // Fanout: register with both canonical owners so the
                        // tap receives current EQ + balance state (and future changes).
                        // Sample rate is still unknown here (tapPrepare hasn't fired);
                        // the EQ registry recomputes when `pendingSampleRate` lands.
                        self.equalizer.registerVideoTapContext(context)
                        self.registerVideoTapContextForBalance(context)
                        return mix
                    } catch {
                        AppLog.error(.audio, "Video tap audio mix build failed: \(error)")
                        return nil
                    }
                },
                isStillRelevant: { [weak self] in
                    guard let self else { return false }
                    return gen == self.videoLoadGeneration
                }
            )

            guard gen == self.videoLoadGeneration else { return }
            // Gate auto-play on intended transport state — the user may
            // have paused or stopped while the asset was loading. The
            // load itself is still useful (the new player is constructed
            // and ready); it just doesn't auto-start.
            guard case .playing = self.playbackState else { return }
            self.videoPlaybackController.play()
        }
    }

    /// Repeat mode (Winamp 5 Modern: off/all/one with "1" badge)
    var repeatMode: AppSettings.RepeatMode {
        get { AppSettings.instance().repeatMode }
        set { AppSettings.instance().repeatMode = newValue }
    }

    // MARK: - Equalizer Forwarding

    var preamp: Float {
        get { equalizer.preamp }
        set { equalizer.preamp = newValue }
    }
    var eqBands: [Float] {
        get { equalizer.eqBands }
        set { equalizer.eqBands = newValue }
    }
    var isEqOn: Bool {
        get { equalizer.isEqOn }
        set { equalizer.isEqOn = newValue }
    }
    var eqAutoEnabled: Bool {
        get { equalizer.eqAutoEnabled }
        set { equalizer.eqAutoEnabled = newValue }
    }
    var eqPresetStore: EQPresetStore { equalizer.eqPresetStore }
    var userPresets: [EQPreset] { equalizer.userPresets }
    var visualizerLevels: [Float] { visualizerPipeline.levels }
    var appliedAutoPresetTrack: String? {
        get { equalizer.appliedAutoPresetTrack }
        set { equalizer.appliedAutoPresetTrack = newValue }
    }
    var channelCount: Int = 2
    /// Lifetime-average bitrate from file metadata, in kbps. Shown by
    /// `TrackInfoView` as static track info. The render-driven displayed
    /// bitrate (which fluctuates for VBR) goes through `bitrateTracker`
    /// and the `BitrateSource` protocol.
    var bitrate: Int = 0
    var sampleRate: Int = 0

    // MARK: - BitrateSource

    /// Per-track render-driven bitrate tracker. Seeded synchronously from
    /// the file's lifetime-average bitrate when a track loads, then
    /// replaced by per-packet VBR markers when the detailed background
    /// scan finishes.
    let bitrateTracker = BitrateTracker()

    /// Sample rate the tracker's frame positions are expressed in — the
    /// file's source `mSampleRate` from `kAudioFilePropertyDataFormat`,
    /// returned by `LocalFilePacketScanner`. Used for both
    /// `renderSampleRate` and the rate-conversion of `renderFramePosition`
    /// so the marker query and the render position always share one
    /// coordinate system (matters for HE-AAC SBR files, where the source
    /// rate differs from `AVAudioFile.processingFormat.sampleRate`).
    @ObservationIgnored private var bitrateScanSampleRate: Float64 = 0

    /// Identifies the in-flight scan task so a slow scan for a previous
    /// track can be ignored if the user switches tracks before it finishes.
    @ObservationIgnored private var bitrateScanGeneration: UInt64 = 0

    /// Per-frame declared bitrate for the current MP3, populated when the
    /// detailed scan finishes. When present it drives `currentBitrate` from
    /// the frame-header bitrate; nil for non-MP3 files and while scanning,
    /// where the windowed `bitrateTracker` readout is used.
    @ObservationIgnored private var declaredBitrate: DeclaredBitrateSteps?

    var renderFramePosition: UInt64 {
        guard bitrateScanSampleRate > 0, let engine else { return 0 }
        return UInt64(engine.currentPlaybackSeconds * bitrateScanSampleRate)
    }

    var renderSampleRate: Float64 { bitrateScanSampleRate }

    /// Bitrate (bits/second) of the frame currently playing. For MP3 this is
    /// the declared frame-header bitrate; for other formats it falls back to
    /// the marker-based windowed average.
    var currentBitrate: Int {
        if let bps = declaredBitrate?.bitsPerSecond(at: renderFramePosition) {
            return bps
        }
        return bitrateTracker.bitrate(
            renderFramePosition: renderFramePosition,
            sampleRate: renderSampleRate
        )
    }

    // MARK: - Init / Deinit

    init() {
        if let saved = UITestSupport.defaults.object(forKey: Keys.volume) as? Float {
            self.volume = saved
        }
        if let saved = UITestSupport.defaults.object(forKey: Keys.balance) as? Float {
            self.balance = saved
        }

        engine = AudioEngineController(eqNode: equalizer.eqNode, visualizerPipeline: visualizerPipeline)

        // Poll each registered video-tap Context's sample rate on the
        // visualizer's 30 Hz tick, so EQ coefficients recompute once tapPrepare
        // publishes the real rate (e.g. EQ already on when a video starts).
        visualizerPipeline.onPollTick = { [weak self] in
            self?.equalizer.pollVideoTapSampleRates()
        }

        // Wire engine callbacks
        engine.onProgressUpdate = { [weak self] currentTime, progress in
            guard let self else { return }
            if self.currentTrack?.cueSlice != nil {
                // Virtual slice transition: the engine is playing one segment that
                // spans the whole run, so progress crossing a slice boundary means
                // we've moved to the next slice — advance state without touching
                // the player. Search the run rather than stepping one, so a long
                // tick interval doesn't strand us on a slice we've already passed.
                if let covering = self.sliceCovering(absoluteTime: currentTime),
                   covering.id != self.currentTrack?.id {
                    self.virtualSliceAdvance(to: covering)
                }
                guard let slice = self.currentTrack?.cueSlice else { return }
                let sliceCurrent = max(0, min(currentTime - slice.startTime, slice.duration))
                let sliceProgress = slice.duration > 0 ? sliceCurrent / slice.duration : 0
                self.publishPlaybackTime(sliceCurrent, progress: sliceProgress)
            } else {
                self.publishPlaybackTime(currentTime, progress: self.currentDuration > 0 ? progress : 0)
            }
        }
        engine.onPlaybackEnded = { [weak self] seekID in
            self?.onPlaybackEnded(fromSeekID: seekID)
        }
        engine.onBridgeStateChanged = { [weak self] isActive in
            self?.isBridgeActive = isActive
        }
        engine.onEngineWillReconfigure = { [weak self] snapshot in
            self?.handleEngineWillReconfigure(snapshot: snapshot)
        }
        engine.onEngineDidReconfigure = { [weak self] in
            self?.handleEngineDidReconfigure()
        }

        // Apply restored volume/balance to engine nodes
        engine.setVolume(volume)
        engine.setBalance(balance)

        // Sync initial visualizer mode
        visualizerPipeline.useSpectrum = AppSettings.instance().visualizerMode == .spectrum

        // Setup video playback callbacks
        videoPlaybackController.onPlaybackEnded = { [weak self] in
            Task { @MainActor in
                self?.onPlaybackEnded()
            }
        }
        videoPlaybackController.onTimeUpdate = { [weak self] time, duration, progress in
            guard let self else { return }
            self.currentTime = time
            self.currentDuration = duration
            self.playbackProgress = progress
        }
        videoPlaybackController.volume = volume
    }

    isolated deinit {
        engine.shutdown()
    }

    // MARK: - State Machine

    private func transition(to newState: PlaybackState) {
        guard playbackState != newState else { return }
        playbackState = newState
        switch newState {
        case .playing:
            setDerivedState(isPlaying: true, isPaused: false)
        case .paused:
            setDerivedState(isPlaying: false, isPaused: true)
        default:
            setDerivedState(isPlaying: false, isPaused: false)
        }
    }

    private func setDerivedState(isPlaying: Bool, isPaused: Bool) {
        if self.isPlaying != isPlaying { self.isPlaying = isPlaying }
        if self.isPaused != isPaused { self.isPaused = isPaused }
    }

    private func shouldIgnoreCompletion(from seekID: UUID?) -> Bool {
        if let seekID, seekID != currentSeekID { return true }
        if seekGuardActive && seekID == nil { return true }
        if case .stopped(let reason) = playbackState,
           reason == .manual || reason == .ejected { return true }
        return false
    }

    // MARK: - Track Management

    @discardableResult
    func addTrack(
        url: URL,
        loadMetadata: @escaping (URL) async -> MetadataLoader.TrackMetadata = MetadataLoader.loadTrackMetadata
    ) -> Task<Void, Never>? {
        let normalizedURL = url.standardizedFileURL

        if playlistController.containsTrack(url: normalizedURL) {
            AppLog.debug(.audio, "Track already pending or in playlist: \(normalizedURL.lastPathComponent)")
            return nil
        }

        AppLog.debug(.audio, "Adding track from \(normalizedURL.lastPathComponent)")
        playlistController.addPendingURL(normalizedURL)

        let placeholder = Track(
            url: normalizedURL,
            title: normalizedURL.lastPathComponent,
            artist: Track.loadingArtist,
            duration: 0.0
        )

        playlistController.addPlaceholder(placeholder)

        let generation = playlistGeneration
        let request = TrackMetadataRequest(kind: .initial(normalizedURL))
        metadataRequests[placeholder.id] = request
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.metadataRequests[placeholder.id]?.id == request.id {
                    self.playlistController.removePendingURL(normalizedURL)
                    self.metadataRequests[placeholder.id] = nil
                }
            }

            AppLog.debug(.audio, "Loading metadata for \(normalizedURL.lastPathComponent)")
            let metadata = await loadMetadata(normalizedURL)

            guard self.playlistGeneration == generation,
                  self.metadataRequests[placeholder.id]?.id == request.id,
                  self.playlist.contains(where: { $0.id == placeholder.id && $0.url == normalizedURL }) else {
                AppLog.debug(.audio, "Discarding stale metadata for \(normalizedURL.lastPathComponent) — playlist changed")
                return
            }

            var track = placeholder
            track.title = metadata.title
            track.artist = metadata.artist
            track.duration = metadata.duration
            AppLog.debug(.audio, "Metadata loaded - title: '\(track.title)', artist: '\(track.artist)', duration: \(track.duration)s")

            if self.playlistController.replacePlaceholder(id: placeholder.id, with: track) {
                if self.currentTrack?.id == placeholder.id {
                    AppLog.debug(.audio, "Updating current track metadata")
                    self.currentTrack = track
                    self.currentTitle = "\(track.artist) - \(track.title)"
                    // Don't overwrite currentDuration from metadata (AVAsset.duration)
                    // when the engine has the current audio file loaded. Engine file
                    // duration is the authoritative runtime source — metadata duration
                    // can diverge on VBR/compressed files, causing seek bar drift.
                    // Use metadata duration only for non-audio or before file loads.
                    if self.currentMediaType != .audio || self.engine.currentFileDuration <= 0 {
                        self.currentDuration = track.duration
                    }
                    self.currentTrackURL = track.url
                    self.onTrackMetadataUpdate?(track)
                }
            }
        }
    }

    @discardableResult
    func editPlaylistEntry(
        id: UUID, expectedURL: URL, url: URL,
        loadMetadata: @escaping (URL) async -> MetadataLoader.TrackMetadata = MetadataLoader.loadTrackMetadata
    ) -> Task<Void, Never>? {
        guard expectedURL != url,
              let original = playlist.first(where: { $0.id == id && $0.url == expectedURL }),
              !original.rejectsStreamTransition(to: url) else { return nil }
        let previousRequest = metadataRequests[id]
        guard playlistController.editEntry(
            id: id, expectedURL: expectedURL, url: url,
            title: url.isFileURL ? url.lastPathComponent : url.absoluteString, artist: ""
        ) != nil else { return nil }
        if let pendingURL = previousRequest?.pendingURL { playlistController.removePendingURL(pendingURL) }
        rebuildCueRunIfNeeded()
        let request = TrackMetadataRequest(kind: .edit)
        metadataRequests[id] = request
        guard url.isFileURL else {
            metadataRequests[id] = nil
            return nil
        }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.metadataRequests[id]?.id == request.id { self.metadataRequests[id] = nil }
            }
            let metadata = await loadMetadata(url)
            guard self.metadataRequests[id]?.id == request.id else { return }
            self.playlistController.editEntry(
                id: id, expectedURL: url, url: url, title: metadata.title, artist: metadata.artist,
                duration: original.duration <= 0 ? original.cueSlice?.duration ?? metadata.duration : nil
            )
        }
    }

    func addStreamTrack(_ track: Track) {
        playlistController.addTrack(track)
    }

    @discardableResult
    func rebuildPlaylistTitles(
        ids: [UUID],
        activeStream: (url: URL, title: String)? = nil,
        loadMetadata: @escaping (URL) async -> MetadataLoader.TrackMetadata = MetadataLoader.loadTrackMetadata
    ) -> Task<Void, Never> {
        let selectedIDs = Set(ids)
        let requests = playlist.filter { selectedIDs.contains($0.id) }.map { track in
            if let pendingURL = metadataRequests[track.id]?.pendingURL {
                playlistController.removePendingURL(pendingURL)
            }
            let request = TrackMetadataRequest(kind: .rebuild)
            metadataRequests[track.id] = request
            return (track, request)
        }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            for (track, request) in requests {
                guard self.metadataRequests[track.id]?.id == request.id,
                      self.playlist.contains(where: { $0.id == track.id && $0.url == track.url }) else { continue }
                let metadata: MetadataLoader.TrackMetadata
                if track.url.isFileURL {
                    metadata = await loadMetadata(track.url)
                } else {
                    let title = activeStream.flatMap { $0.url == track.url ? $0.title : nil } ?? track.url.absoluteString
                    metadata = .init(title: title, artist: "", duration: 0)
                }
                guard self.metadataRequests[track.id]?.id == request.id else { continue }
                self.playlistController.editEntry(
                    id: track.id, expectedURL: track.url, url: track.url,
                    title: metadata.title, artist: metadata.artist,
                    duration: track.isCueSlice ? nil : metadata.duration
                )
                self.metadataRequests[track.id] = nil
            }
        }
    }

    /// Add the tracks parsed from a CUE sheet directly to the playlist, bypassing
    /// the async metadata-load placeholder mechanism used for whole-file adds.
    /// Skips the add if the playlist already contains entries from the same sheet.
    /// - Returns: true if tracks were added, false if the sheet was already present.
    @discardableResult
    func addCueTracks(_ tracks: [Track]) -> Bool {
        guard let sheetURL = tracks.first?.cueSlice?.cueSheetURL else { return false }
        if playlistController.containsCueSheet(url: sheetURL) {
            AppLog.debug(.audio, "CUE sheet already in playlist, skipping: \(sheetURL.lastPathComponent)")
            return false
        }
        for track in tracks {
            playlistController.addTrack(track)
        }
        return true
    }

    /// Unified materialization of parsed M3U entries into the playlist (Spec 005).
    /// EXTINF is the source of truth — no async metadata loading runs for M3U-
    /// loaded files. Sliced entries bypass per-URL dedup; whole-file entries
    /// honor it; streams append directly. Used by auto-restore, `Load List`,
    /// and the M3U branch of `Add Files`.
    func addEntries(_ entries: [M3UEntry]) {
        for entry in entries {
            if let slice = entry.cueSlice {
                let (artist, title) = Self.splitDisplayString(entry.title)
                let track = Track(
                    url: entry.url,
                    title: title.isEmpty ? entry.url.lastPathComponent : title,
                    artist: artist,
                    duration: Double(entry.duration ?? Int(slice.duration)),
                    cueSlice: slice
                )
                playlistController.addTrack(track)
            } else if entry.isRemoteStream {
                let streamTrack = Track(
                    url: entry.url,
                    title: entry.title ?? "Unknown Station",
                    artist: "",
                    duration: 0.0
                )
                playlistController.addTrack(streamTrack)
            } else {
                let normalizedURL = entry.url.standardizedFileURL
                guard !playlistController.containsTrack(url: normalizedURL) else { continue }
                let (artist, title) = Self.splitDisplayString(entry.title)
                let track = Track(
                    url: normalizedURL,
                    title: title.isEmpty ? normalizedURL.lastPathComponent : title,
                    artist: artist,
                    duration: Double(entry.duration ?? 0)
                )
                playlistController.addTrack(track)
            }
        }
    }

    /// Set the playlist selection to the given track without loading or playing
    /// it. Used by Spec 005 auto-restore and `Load List`'s currentIndex apply:
    /// the row is highlighted, the title and duration are shown, `currentTime`
    /// is `0`, and `playbackState` stays whatever it was (typically `.stopped`).
    /// Pressing Play after this call invokes the normal play path against the
    /// selected track, starting from the beginning.
    func selectTrackForPlayback(_ track: Track) {
        currentTrack = track
        currentTitle = "\(track.artist) - \(track.title)"
        currentDuration = track.duration
        currentTrackURL = track.url
        currentTime = 0
        playbackProgress = 0
        playlistController.updatePosition(with: track)
    }

    /// Split EXTINF display string `"Artist - Title"` into components. Returns
    /// `(artist, title)`; if no ` - ` separator is present, the whole string
    /// is the title and the artist defaults to `Track.unknownArtist`.
    static func splitDisplayString(_ display: String?) -> (artist: String, title: String) {
        guard let display, !display.isEmpty else {
            return (Track.unknownArtist, "")
        }
        if let range = display.range(of: " - ") {
            let artist = String(display[..<range.lowerBound])
            let title = String(display[range.upperBound...])
            return (artist, title)
        }
        return (Track.unknownArtist, display)
    }

    func removeTrack(at index: Int) {
        removeTracks(at: [index])
    }

    func removeTracks(at indices: Set<Int>) {
        for index in indices.sorted(by: >) where playlistController.playlist.indices.contains(index) {
            let removedID = playlistController.playlist[index].id
            if let pendingURL = metadataRequests[removedID]?.pendingURL {
                playlistController.removePendingURL(pendingURL)
            }
            metadataRequests[removedID] = nil
            playlistController.removeTrack(at: index)
        }
        endCueRunWithPlaylist()
    }

    func moveTracks(from range: Range<Int>, to destination: Int) {
        playlistController.moveTracks(from: range, to: destination)
    }

    /// Move the tracks at `indices` one row up or down; see
    /// `PlaylistController.moveTracks(at:by:)`. When the move changes which
    /// slices follow the playing one in the current CUE run, re-seek so the
    /// run is rebuilt in the new order.
    @discardableResult
    func moveTracks(at indices: Set<Int>, by step: Int) -> Bool {
        guard playlistController.moveTracks(at: indices, by: step) else { return false }
        rebuildCueRunIfNeeded()
        return true
    }

    func reorderPlaylist(_ ordering: PlaylistOrdering) {
        playlistController.reorder(ordering)
        rebuildCueRunIfNeeded()
    }

    private func rebuildCueRunIfNeeded() {
        if let current = currentTrack, current.isCueSlice,
           isPlaying || isPaused, engine.audioFile != nil,
           let position = runSlices.firstIndex(where: { $0.id == current.id }),
           runSlices[position...].map(\.id) != computeRunSlices(startingAt: current).map(\.id) {
            seek(to: currentTime, resume: isPlaying)
        }
    }

    func replacePlaylist(with tracks: [Track]) {
        playlistGeneration &+= 1
        metadataRequests.removeAll()
        playlistController.clear()
        for track in tracks { playlistController.addTrack(track) }
        endCueRunWithPlaylist()
        AppLog.debug(.audio, "Replaced playlist with \(tracks.count) tracks")
    }

    func clearPlaylist() {
        playlistGeneration &+= 1
        metadataRequests.removeAll()
        playlistController.clear()
        endCueRunWithPlaylist()
    }

    /// End the scheduled CUE run where the playlist now ends it, so slices that
    /// left the playlist are not heard. Playback continues uninterrupted unless
    /// audio past the new end is already scheduled; then it re-seeks to the
    /// current position.
    private func endCueRunWithPlaylist() {
        guard let current = currentTrack, current.isCueSlice, !runSlices.isEmpty,
              isPlaying || isPaused, engine.audioFile != nil else {
            runSlices = []
            return
        }
        guard let scheduledEnd = runSlices.last?.cueSlice?.endTime else { return }
        // The segment is never lengthened here, even when the playlist now joins
        // more slices onto the run.
        let run = computeRunSlices(startingAt: current).prefix { slice in
            (slice.cueSlice?.endTime ?? .infinity) <= scheduledEnd
        }
        guard let end = run.last?.cueSlice?.endTime else { return }
        if end == scheduledEnd || engine.shortenScheduledSegment(toSeconds: end) {
            runSlices = Array(run)
        } else {
            seek(to: currentTime, resume: isPlaying)
        }
    }

    func playTrack(track: Track) {
        cancelPendingReconfigure()
        guard !track.isStream else {
            AppLog.error(.audio, "Cannot play internet radio streams. Stream URL: \(track.url). Use PlaybackCoordinator to route streams to StreamPlayer.")
            return
        }

        updatePlaylistPosition(with: track)

        currentSeekID = UUID()
        seekGuardActive = true

        engine.stopAudio()
        engine.invalidateProgressTimer()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            self.seekGuardActive = false
        }

        currentTrack = track
        currentTitle = "\(track.artist) - \(track.title)"
        currentDuration = track.duration
        currentTrackURL = track.url
        currentTime = 0
        playbackProgress = 0
        transition(to: .preparing)
        seekGuardActive = false
        playlistController.resetEnded()

        AppLog.info(.audio, "Playing track '\(track.title)'")

        let mediaType = detectMediaType(url: track.url)

        if currentMediaType != mediaType {
            if currentMediaType == .video {
                invalidateInFlightVideoLoad()
                pauseAndDetachVideoTapIfNeeded()
                videoPlaybackController.cleanup()
                visualizerPipeline.stopVideoVisualization()
                AppLog.debug(.audio, "Switching from video to audio - cleanup complete")
            } else if currentMediaType == .audio {
                engine.removeVisualizerTapIfNeeded()
                AppLog.debug(.audio, "Switching from audio to video - tap removed")
            }
        }

        currentMediaType = mediaType

        switch mediaType {
        case .audio:
            loadAudioFile(for: track)
        case .video:
            pauseAndDetachVideoTapIfNeeded()
            startVideoLoad(track: track)
            visualizerPipeline.startVideoVisualization()
            transition(to: .playing)
        }

        if equalizer.eqAutoEnabled {
            equalizer.applyAutoPreset(for: track)
        }

        if mediaType == .audio {
            play()
        }
    }

    private func detectMediaType(url: URL) -> MediaType {
        let videoExtensions = ["mp4", "mov", "m4v", "avi"]
        return videoExtensions.contains(url.pathExtension.lowercased()) ? .video : .audio
    }

    private func loadAudioFile(for track: Track) {
        do {
            let normalizedTrackURL = track.url.standardizedFileURL
            let loadedURL = engine.currentFileURL?.standardizedFileURL
            let canReuseLoadedFile = track.isCueSlice
                && loadedURL == normalizedTrackURL
                && engine.audioFile != nil

            if !canReuseLoadedFile {
                try engine.loadFile(url: track.url)
            }

            currentSeekID = UUID()
            if let slice = track.cueSlice {
                // Schedule the whole run of consecutive same-file slices as ONE segment.
                // This keeps the decoder running across slice boundaries (separate
                // scheduleSegment calls would each re-prime the MP3 decoder, eating
                // ~26ms of audio at every transition). Slice-level state updates
                // happen in the progress callback.
                runSlices = computeRunSlices(startingAt: track)
                let runEndTime = runSlices.last?.cueSlice?.endTime ?? slice.endTime
                _ = engine.scheduleFrom(
                    time: slice.startTime,
                    endTime: runEndTime,
                    seekID: currentSeekID
                )
            } else {
                runSlices = []
                _ = engine.scheduleFrom(time: 0, seekID: currentSeekID)
            }
            engine.setVolume(volume)
            engine.setBalance(balance)

            // For non-CUE tracks, sync currentDuration from the loaded file.
            // For CUE slices, currentDuration was already set from track.duration (slice length)
            // in playTrack and must not be overwritten with the file duration.
            if !track.isCueSlice {
                let fileDuration = engine.currentFileDuration
                if fileDuration.isFinite && fileDuration > 0 {
                    currentDuration = fileDuration
                }
            }

            Task { @MainActor [weak self] in
                if let props = await MetadataLoader.loadAudioProperties(from: track.url) {
                    self?.channelCount = props.channelCount
                    self?.bitrate = props.bitrate
                    self?.sampleRate = props.sampleRate
                }
            }

            // Skip the scan when reusing the file across CUE slices — the
            // tracker's markers and `bitrateScanSampleRate` from the prior
            // slice are still valid (same packet table).
            if !canReuseLoadedFile {
                scanBitrateMarkers(for: track.url)
            }
        } catch {
            AppLog.error(.audio, "Failed to open file: \(error)")
            engine.clearFile()
            transition(to: .stopped(.manual))
        }
    }

    /// Walk the playlist forward from `start` collecting every consecutive same-file
    /// CUE slice whose `cueSlice.startTime` equals the previous slice's `endTime`.
    /// The result is the run of slices a single `scheduleSegment` call covers so the
    /// decoder runs uninterrupted. Stops at: shuffle (where "next" is not the
    /// sequentially-next track), a non-CUE track, a different-file slice,
    /// a non-contiguous slice, or end of playlist (without wrapping for repeat-all
    /// to avoid an unbounded run).
    private func computeRunSlices(startingAt start: Track) -> [Track] {
        guard start.isCueSlice else { return [] }
        let playlist = playlistController.playlist
        guard let startIdx = playlist.firstIndex(of: start) else { return [start] }
        if playlistController.shuffleEnabled {
            return [start]
        }
        var run: [Track] = [start]
        let runURL = start.url.standardizedFileURL
        var idx = startIdx
        while idx + 1 < playlist.count {
            idx += 1
            let candidate = playlist[idx]
            guard let candidateSlice = candidate.cueSlice,
                  candidate.url.standardizedFileURL == runURL,
                  let lastSlice = run.last?.cueSlice,
                  abs(candidateSlice.startTime - lastSlice.endTime) < 0.001 else {
                break
            }
            run.append(candidate)
        }
        return run
    }

    /// Find the slice in the current run whose `[startTime, endTime)` contains
    /// the engine's absolute file time. Returns nil when `absoluteTime` is outside
    /// every slice in the run (e.g., transient tail past the run end before the
    /// completion handler fires).
    private func sliceCovering(absoluteTime: Double) -> Track? {
        runSlices.first(where: { track in
            guard let slice = track.cueSlice else { return false }
            return absoluteTime >= slice.startTime && absoluteTime < slice.endTime
        })
    }

    /// Advance observable state to a slice that the engine is already playing as
    /// part of the current run. No engine interaction — the audio has not been
    /// stopped or rescheduled, only our bookkeeping has caught up to it.
    private func virtualSliceAdvance(to track: Track) {
        playlistController.updatePosition(with: track)
        currentTrack = track
        currentTitle = "\(track.artist) - \(track.title)"
        currentDuration = track.duration
        currentTrackURL = track.url
        playlistController.resetEnded()
        onPlaylistAdvanceRequest?(track)
    }

    // MARK: - Transport

    func play() {
        cancelPendingReconfigure()
        if playlistController.hasEnded && !playlist.isEmpty {
            playTrack(track: playlist[0])
            return
        }

        if currentMediaType == .video {
            videoPlaybackController.play()
            transition(to: .playing)
            AppLog.debug(.audio, "Play (Video)")
            return
        }

        guard engine.audioFile != nil else {
            AppLog.warn(.audio, "No track loaded to play.")
            return
        }

        let fileDuration = engine.currentFileDuration
        if currentTime >= fileDuration - 0.01 {
            onPlaybackEnded()
            return
        }

        guard engine.startEngineIfNeeded() else {
            AppLog.error(.audio, "Play aborted — engine failed to start")
            return
        }

        engine.installVisualizerTapIfNeeded()
        engine.playAudio()
        engine.startProgressTimer()
        transition(to: .playing)
        seekGuardActive = false
        AppLog.debug(.audio, "Play")
    }

    func pause() {
        // Mid route-change the engine has already auto-stopped: keep the snapshot so
        // the did-handler reschedules, but record the pause so it doesn't resume.
        if let snapshot = pendingReconfigureSnapshot, currentMediaType == .audio {
            pendingReconfigureSnapshot = PreReconfigureSnapshot(
                wasPlaying: false,
                wasPaused: true,
                currentTime: snapshot.currentTime,
                wasStreamBridge: snapshot.wasStreamBridge
            )
            engine.removeVisualizerTapIfNeeded()
            transition(to: .paused)
            AppLog.debug(.audio, "Pause (during route change)")
            return
        }
        cancelPendingReconfigure()
        if currentMediaType == .video {
            videoPlaybackController.pause()
            transition(to: .paused)
            AppLog.debug(.audio, "Pause (Video)")
            return
        }

        guard engine.isPlayerNodePlaying else { return }
        engine.pauseAudio()
        engine.removeVisualizerTapIfNeeded()
        transition(to: .paused)
        seekGuardActive = false
        AppLog.debug(.audio, "Pause")
    }

    func stop() {
        cancelPendingReconfigure()
        transition(to: .stopped(.manual))

        if currentMediaType == .video {
            invalidateInFlightVideoLoad()
            pauseAndDetachVideoTapIfNeeded()
            videoPlaybackController.stop()
            visualizerPipeline.stopVideoVisualization()
            currentMediaType = .audio
            AppLog.debug(.audio, "Stop (Video) - cleaned up AVPlayer")
        }

        engine.stopAudio()
        currentSeekID = UUID()
        runSlices = []
        _ = engine.scheduleFrom(time: 0, seekID: currentSeekID)

        currentTrack = nil
        currentTitle = "No Track Loaded"
        currentTrackURL = nil
        currentDuration = 0.0
        currentTime = 0
        playbackProgress = 0
        engine.invalidateProgressTimer()
        engine.removeVisualizerTapIfNeeded()

        bitrate = 0
        sampleRate = 0
        channelCount = 2
        seekGuardActive = false
        AppLog.debug(.audio, "Stop")
    }

    /// Two-phase scan: a synchronous seed derived from the already-loaded
    /// `AVAudioFile` (frame count) and the file's on-disk size gives the
    /// tracker a 2-marker lifetime-average bitrate immediately — both
    /// inputs are available the instant `engine.loadFile` returns, so the
    /// seed never depends on Core Audio properties (`EstimatedDuration`,
    /// `AudioDataByteCount`) that may not be populated on first open of a
    /// VBR file. A detached detailed scan then replaces the seed with
    /// per-packet VBR markers. Generation-checked so a slow scan can't
    /// overwrite a newer track's markers.
    private func scanBitrateMarkers(for url: URL) {
        bitrateScanGeneration &+= 1
        let generation = bitrateScanGeneration
        declaredBitrate = nil

        if let audioFile = engine?.audioFile {
            let rate = audioFile.processingFormat.sampleRate
            let totalFrames = UInt64(max(0, audioFile.length))
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            bitrateScanSampleRate = rate
            bitrateTracker.replaceMarkers(
                BitrateTracker.seedMarkers(totalFrames: totalFrames, totalCompressedBytes: fileSize)
            )
        } else {
            bitrateScanSampleRate = 0
            bitrateTracker.reset()
        }

        Task.detached(priority: .utility) {
            guard let result = LocalFilePacketScanner.scan(url: url) else { return }
            await MainActor.run { [weak self] in
                guard let self, generation == self.bitrateScanGeneration else { return }
                self.bitrateScanSampleRate = result.sampleRate
                self.bitrateTracker.replaceMarkers(result.markers)
                self.declaredBitrate = result.declaredBitrate
            }
        }
    }

    func eject() {
        stop()
        transition(to: .stopped(.ejected))
        playlistGeneration &+= 1
        playlistController.clear()
        currentTrack = nil
        currentTrackURL = nil
        currentTitle = "No Track Loaded"
        currentDuration = 0.0
        currentTime = 0.0
        playbackProgress = 0.0
        appliedAutoPresetTrack = nil
        engine.clearFile()
        bitrateTracker.reset()
        bitrateScanGeneration &+= 1
        bitrateScanSampleRate = 0
        declaredBitrate = nil
        AppLog.info(.audio, "Eject - cleared playlist and reset playback state")
    }

    // MARK: - Equalizer Forwarding (backed by EqualizerController)

    func setPreamp(value: Float) { equalizer.setPreamp(value: value) }
    func setEqBand(index: Int, value: Float) { equalizer.setEqBand(index: index, value: value) }
    func toggleEq(isOn: Bool) { equalizer.toggleEq(isOn: isOn) }
    func applyPreset(_ preset: EqfPreset) { equalizer.applyPreset(preset) }
    func applyEQPreset(_ preset: EQPreset) { equalizer.applyEQPreset(preset) }
    func getCurrentEQPreset(name: String) -> EQPreset { equalizer.getCurrentEQPreset(name: name) }
    func saveUserPreset(named name: String) { equalizer.saveUserPreset(named: name) }
    func deleteUserPreset(id: UUID) { equalizer.deleteUserPreset(id: id) }
    func importEqfPreset(from url: URL) { equalizer.importEqfPreset(from: url) }

    func savePresetForCurrentTrack() {
        guard let t = currentTrack else { return }
        equalizer.savePresetForCurrentTrack(t)
    }

    func setAutoEQEnabled(_ isEnabled: Bool) {
        equalizer.setAutoEQEnabled(isEnabled, currentTrack: currentTrack)
    }

    // MARK: - Stream Bridge Forwarding (backed by AudioEngineController)

    func activateStreamBridge(ringBuffer: LockFreeRingBuffer, sampleRate: Float64) {
        engine.activateStreamBridge(ringBuffer: ringBuffer, sampleRate: sampleRate)
        engine.setVolume(volume)
        engine.setBalance(balance)
    }

    func deactivateStreamBridge() {
        engine.deactivateStreamBridge()
    }

    /// No-op when the stream bridge is inactive.
    func setStreamSilenced(_ silenced: Bool) {
        engine.setStreamSilenced(silenced)
    }

    #if DEBUG
    var isStreamSilenceGateActive: Bool { engine.isStreamSilenceGateActive }
    #endif

    /// The audio IO workgroup from the engine output node.
    /// Valid only while the engine is running (i.e., after bridge activation).
    var audioWorkgroup: os_workgroup_t? {
        engine.audioWorkgroup
    }

    #if DEBUG
    var engineForTesting: AudioEngineController { engine }
    #endif

    // MARK: - Seeking / Scrubbing

    func seekToPercent(_ percent: Double, resume: Bool? = nil) {
        if currentMediaType == .video {
            videoPlaybackController.seekToPercent(percent, resume: resume, completion: videoSeekCompletion)
            return
        }

        guard engine.audioFile != nil else {
            AppLog.warn(.audio, "seekToPercent: No audio file loaded")
            return
        }

        // For CUE slices, percent is relative to the slice — seek() does the offset mapping.
        let targetTime: Double
        if let slice = currentTrack?.cueSlice {
            targetTime = percent * slice.duration
        } else {
            targetTime = percent * engine.currentFileDuration
        }
        seek(to: targetTime, resume: resume)
    }

    func seek(to time: Double, resume: Bool? = nil) {
        cancelPendingReconfigure()
        if currentMediaType == .video {
            videoPlaybackController.seek(to: time, resume: resume, completion: videoSeekCompletion)
            return
        }

        guard engine.audioFile != nil else {
            AppLog.warn(.audio, "seek: Cannot seek - no audio file loaded")
            return
        }

        let shouldPlay = resume ?? isPlaying
        seekGuardActive = true
        currentSeekID = UUID()
        engine.invalidateProgressTimer()

        // For CUE slices, `time` is slice-relative; translate to absolute file time
        // and bound the scheduled segment to the END of the current run, not just
        // the current slice. Bounding to slice.endTime would split the single-segment
        // run on every seek and cost the gapless property until the next track change.
        // Recompute the run against the current playlist — anything that changed it
        // (track removal, shuffle/repeat toggle) needs to flow into the new bound.
        let absoluteTime: Double
        let scheduleEndTime: Double?
        let targetProgress: Double
        let sliceRelativeTime: Double
        if let current = currentTrack, let slice = current.cueSlice {
            runSlices = computeRunSlices(startingAt: current)
            let clampedInSlice = max(0, min(time, slice.duration))
            absoluteTime = slice.startTime + clampedInSlice
            scheduleEndTime = runSlices.last?.cueSlice?.endTime ?? slice.endTime
            targetProgress = slice.duration > 0 ? clampedInSlice / slice.duration : 0
            sliceRelativeTime = clampedInSlice
        } else {
            let fileDuration = engine.currentFileDuration
            absoluteTime = time
            scheduleEndTime = nil
            targetProgress = fileDuration > 0 ? time / fileDuration : 0
            sliceRelativeTime = time
        }

        let audioScheduled = engine.scheduleFrom(
            time: absoluteTime,
            endTime: scheduleEndTime,
            seekID: currentSeekID
        )

        currentTime = sliceRelativeTime
        playbackProgress = targetProgress

        if audioScheduled && shouldPlay {
            engine.startEngineIfNeeded()
            engine.installVisualizerTapIfNeeded()
            engine.playAudio()
            engine.startProgressTimer()
            transition(to: .playing)
        } else if !audioScheduled {
            transition(to: .stopped(.completed))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.onPlaybackEnded()
            }
        } else {
            transition(to: .paused)
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.seekGuardActive = false
        }
    }

    // MARK: - Engine Reconfiguration Handlers

    /// Discard any in-flight reconfigure-resume context. Called from user-intent
    /// entry points (play/pause/stop/seek/playTrack) so that a stale `onDid`
    /// callback fired during the 150 ms debounce window can't override the
    /// user's new intent. handleEngineDidReconfigure early-returns when
    /// `pendingReconfigureSnapshot` is nil, so the snapshot nil-out is the
    /// cancel hook.
    ///
    /// Also clears `seekGuardActive` and `isHandlingCompletion` — the will-handler
    /// armed both, and the did-handler is the only path that schedules their
    /// 100/200 ms release tasks. Without this clear, the early-returned did
    /// would leave both guards stuck on indefinitely, wedging the next
    /// `onPlaybackEnded` completion. (No-op when no burst is in flight; both
    /// fields are independently managed by the seek() / onPlaybackEnded paths.)
    private func cancelPendingReconfigure() {
        pendingReconfigureSnapshot = nil
        seekGuardActive = false
        isHandlingCompletion = false
    }

    /// Invoked at the START of an output-route reconfigure burst (Control Center,
    /// AirPlay, HDMI hot-plug, sleep/wake). Captures the engine's pre-rewire
    /// snapshot and arms seek guards before the engine restart fires a stale
    /// playerNode completion. The matching `handleEngineDidReconfigure` consumes
    /// the stored snapshot to decide whether to resume.
    ///
    /// **Pairing note:** if `stop()` or `deinit` interrupts the burst before
    /// `onDidReconfigure` fires, the 100/200 ms guard release tasks scheduled
    /// inside `handleEngineDidReconfigure` never run. The user-intent entry
    /// points (play/pause/stop/seek/playTrack) cover this gap by calling
    /// `cancelPendingReconfigure()`, which clears both guards. The only
    /// remaining "stuck guards" case is observer-stop / deinit during a burst
    /// without any subsequent user action — and at that point AudioPlayer
    /// itself is being torn down, so the leftover state is harmless.
    private func handleEngineWillReconfigure(snapshot: PreReconfigureSnapshot) {
        // AVPlayer handles its own route changes; arming the guards during video
        // would swallow the video's end-of-item completion.
        guard currentMediaType == .audio else { return }
        // The engine captures its snapshot at notification-receipt time, by
        // which point the system has ALREADY auto-stopped the engine —
        // `playerNode.isPlaying` is false and `playerNode.lastRenderTime` is
        // nil. The engine's `wasPlaying` / `currentTime` fields are therefore
        // unreliable. Override with AudioPlayer's own state: `isPlaying` is
        // transition-managed (reflects user intent, not engine running state)
        // and `exactCurrentTime` is updated by the progress timer ~100 ms before
        // the reconfigure — accurate to within one tick.
        let corrected = PreReconfigureSnapshot(
            wasPlaying: isPlaying,
            wasPaused: isPaused,
            currentTime: exactCurrentTime,
            wasStreamBridge: snapshot.wasStreamBridge
        )
        pendingReconfigureSnapshot = corrected
        // Bump currentSeekID BEFORE engine restart so the impending stale
        // playerNode completion (carrying the OLD seekID) is filtered by
        // shouldIgnoreCompletion. Same pattern as seek() / playTrack().
        currentSeekID = UUID()
        seekGuardActive = true
        isHandlingCompletion = true
    }

    /// Invoked once at the END of a reconfigure burst (150 ms quiet window).
    /// The engine has been restarted and stream-bridge graph format refreshed
    /// for the new output device. AudioPlayer re-applies volume + balance,
    /// reschedules the local-file player from the saved time, and releases
    /// seek guards on the same 100/200 ms cadence as `seek()`.
    private func handleEngineDidReconfigure() {
        guard let snapshot = pendingReconfigureSnapshot else { return }
        pendingReconfigureSnapshot = nil

        // 1. Re-apply volume + balance — engine nodes may have been recreated.
        engine.setVolume(volume)
        engine.setBalance(balance)

        // 2. Local-file path: ALWAYS reschedule from saved time, even when paused.
        //    play() does NOT itself reschedule, so a subsequent play() would
        //    resume the now-detached pre-restart segment. Audio media only: the
        //    previous track's file stays loaded during video and must not resume.
        if currentMediaType == .audio && !snapshot.wasStreamBridge && engine.audioFile != nil {
            // CUE slices keep currentTime slice-relative; the engine schedules in file time.
            if let slice = currentTrack?.cueSlice {
                _ = engine.scheduleFrom(
                    time: slice.startTime + snapshot.currentTime,
                    endTime: runSlices.last?.cueSlice?.endTime ?? slice.endTime,
                    seekID: currentSeekID
                )
            } else {
                _ = engine.scheduleFrom(time: snapshot.currentTime, seekID: currentSeekID)
            }
            currentTime = snapshot.currentTime
            if snapshot.wasPlaying {
                engine.startEngineIfNeeded()
                engine.installVisualizerTapIfNeeded()
                engine.playAudio()
                engine.startProgressTimer()
                transition(to: .playing)
            } else if snapshot.wasPaused {
                transition(to: .paused)
            }
            // Stopped / completed: rescheduled so a later play() starts cleanly; state unchanged.
        }
        // 3. Stream-bridge path: AVAudioSourceNode + ring buffer survived; the
        //    workgroup refresh is delegated to PlaybackCoordinator.
        // 4. Video path: AVPlayer and its audioMix tap live outside the engine,
        //    so there is nothing to refresh here — paused stays paused.

        // 5. Release seek guards on the same cadence as seek() / onPlaybackEnded.
        //    Modern Duration API (Swift 5.7+) — matches the pattern introduced
        //    in AudioEngineConfigurationObserver.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            self?.seekGuardActive = false
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.isHandlingCompletion = false
        }

        // 6. Notify external subscribers (PlaybackCoordinator refreshes the
        //    stream workgroup; future subscribers may update Now Playing, etc.).
        onEngineReconfigured?()
    }

    /// Shared completion handler for video seek operations.
    /// Syncs video playback state back to AudioPlayer after AVPlayer seek completes.
    private var videoSeekCompletion: @Sendable (Double) -> Void {
        { [weak self] (actualTime: Double) in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = actualTime
                self.playbackProgress = self.videoPlaybackController.progress
                self.currentDuration = self.videoPlaybackController.duration
                self.transition(to: self.videoPlaybackController.isPlaying ? .playing : .paused)
            }
        }
    }

    // MARK: - Visualizer Forwarding (backed by VisualizerPipeline)

    /// Live, unquantized playback position (seconds), for consumers that need
    /// precision such as relative seek. The observable `currentTime` is
    /// quantized to whole seconds so the readout does not re-render 10×/second.
    var livePlaybackTime: Double { engine.currentPlaybackSeconds }

    /// Whole-second bucket the MM:SS counter shows.
    static func displaySecond(_ time: Double) -> Int { Int(time) }

    /// Finest grid the seek thumb can land on: the bar's 248−29 pt travel over a
    /// quarter point, which is one screen pixel at a 2× backing scale under the
    /// 2× double-size mode. Coarser grids are subsets of it, so bucketing here
    /// never misses a step the thumb would have taken.
    private static let thumbSteps = (248.0 - 29.0) * 4

    /// Bucket of the seek bar's travel that `progress` falls in. Two values in
    /// the same bucket put the thumb on the same screen pixel.
    static func thumbStep(_ progress: Double) -> Int { Int(progress * thumbSteps) }

    /// Publish playback position, skipping the observable write when the value
    /// the UI derives from it is unchanged — the counter advances once a second
    /// and the thumb only when it reaches the next screen pixel, both slower than
    /// the 10 Hz timer. The skipped writes also make the paused state cost
    /// nothing to render.
    private func publishPlaybackTime(_ time: Double, progress: Double) {
        if Self.displaySecond(time) != Self.displaySecond(currentTime) {
            currentTime = time
        }
        exactCurrentTime = time
        if Self.thumbStep(progress) != Self.thumbStep(playbackProgress) {
            playbackProgress = progress
        }
    }

    /// The feed that file and stream decoding both write analyzer frames to.
    var analyzerFeed: SpectrumBandFeed { visualizerPipeline.analyzerFeed }

    func spectrumBands() -> [Float] {
        visualizerPipeline.spectrumBands(
            isPlaying: isVisualizerRendering && !engine.isStreamSilent,
            playbackTime: engine.spectrumPlaybackSeconds,
            usesTap: currentMediaType == .video
        )
    }

    func getWaveformSamples(count: Int) -> [Float] {
        visualizerPipeline.getWaveformSamples(count: count)
    }

    func snapshotButterchurnFrame() -> ButterchurnFrame? {
        guard isVisualizerRendering else { return nil }
        return visualizerPipeline.snapshotButterchurnFrame()
    }

    // MARK: - Playback Completion

    private func onPlaybackEnded(fromSeekID: UUID? = nil) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            guard !self.isHandlingCompletion else { return }

            if self.shouldIgnoreCompletion(from: fromSeekID) { return }

            self.isHandlingCompletion = true
            // The scheduled segment can span an entire run of consecutive same-file
            // CUE slices, so when it completes we want to advance past the WHOLE run,
            // not into the next slice within it. Snap currentTrack to the last slice
            // in the run before computing the next track — the 0.1s progress timer
            // may not have caught up to it yet at the moment completion fires.
            if let lastInRun = self.runSlices.last,
               self.currentTrack?.id != lastInRun.id {
                self.virtualSliceAdvance(to: lastInRun)
            }
            self.runSlices = []
            self.transition(to: .stopped(.completed))
            // Video that just ended: stop the visualizer poll timer. If the next
            // track is video, playTrack's `.video` branch restarts it; if audio, the
            // video→audio switch stops it again (idempotent). Without this, terminal
            // video completion (no next track) leaks the 30 Hz timer.
            if self.currentMediaType == .video {
                self.visualizerPipeline.stopVideoVisualization()
            }
            self.engine.invalidateProgressTimer()
            self.playbackProgress = 1
            // CUE slices end at slice.duration (slice-relative). Non-CUE audio uses the
            // engine's file duration (authoritative). Video falls back to currentDuration.
            if let slice = self.currentTrack?.cueSlice {
                self.currentTime = slice.duration
            } else if self.currentMediaType == .audio, self.engine.currentFileDuration > 0 {
                self.currentTime = self.engine.currentFileDuration
            } else {
                self.currentTime = self.currentDuration
            }
            let action = self.nextTrack()
            switch action {
            case .requestCoordinatorPlayback(let track), .playLocally(let track):
                self.onPlaylistAdvanceRequest?(track)
            case .none:
                self.onPlaybackFinished?()
            default:
                break
            }
            if !self.isPlaying {
                self.engine.removeVisualizerTapIfNeeded()
            }
            self.seekGuardActive = false

            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                self.isHandlingCompletion = false
            }
        }
    }

    // MARK: - Playlist Navigation

    enum PlaylistAdvanceAction {
        case none
        case restartCurrent
        case playLocally(Track)
        case requestCoordinatorPlayback(Track)
    }

    func updatePlaylistPosition(with track: Track?) {
        playlistController.updatePosition(with: track)
    }

    @discardableResult
    func nextTrack() -> PlaylistAdvanceAction {
        playlistController.updatePosition(with: currentTrack)
        let action = playlistController.nextTrack()
        return handlePlaylistAction(action)
    }

    @discardableResult
    func nextTrack(from track: Track?) -> PlaylistAdvanceAction {
        let action = playlistController.nextTrack(from: track)
        return handlePlaylistAction(action)
    }

    @discardableResult
    func previousTrack() -> PlaylistAdvanceAction {
        playlistController.updatePosition(with: currentTrack)
        let action = playlistController.previousTrack()
        return handlePlaylistAction(action)
    }

    @discardableResult
    func previousTrack(from track: Track?) -> PlaylistAdvanceAction {
        let action = playlistController.previousTrack(from: track)
        return handlePlaylistAction(action)
    }

    private func handlePlaylistAction(_ action: PlaylistController.AdvanceAction) -> PlaylistAdvanceAction {
        switch action {
        case .none:
            return .none
        case .restartCurrent:
            seek(to: 0, resume: true)
            // Repeat-one restart bypasses `playTrack`, so it must re-arm the video
            // visualizer poll timer that `onPlaybackEnded` stopped on completion.
            if currentMediaType == .video {
                visualizerPipeline.startVideoVisualization()
            }
            return .restartCurrent
        case .playTrack(let track):
            playTrack(track: track)
            return .playLocally(track)
        case .requestCoordinatorPlayback(let track):
            return .requestCoordinatorPlayback(track)
        case .endOfPlaylist:
            return .none
        }
    }
}
