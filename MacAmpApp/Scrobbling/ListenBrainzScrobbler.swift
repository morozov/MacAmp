import Foundation
import Observation

/// Reports local-file playback to the user's ListenBrainz account and manages the login to it.
@MainActor
@Observable
final class ListenBrainzScrobbler {
    enum AccountState: Equatable {
        case loggedOut
        case validatingToken
        case loggedIn(username: String)
    }

    /// The outcome of the most recent request to ListenBrainz.
    enum ConnectionStatus: Equatable {
        /// No request has completed since launch or login.
        case unchecked
        case connected
        case failed(message: String)
    }

    /// The most recent listen that ListenBrainz accepted.
    struct SubmittedListen: Codable, Equatable {
        let artist: String
        let title: String
        let submittedAt: Date
    }

    /// A logged-in account. Each login, including a repeated login with the same
    /// token, is a new session, and results of requests made for an earlier
    /// session are discarded.
    private struct Session: Equatable {
        let id = UUID()
        let account: ListenBrainzAccount
    }

    private struct QueuedListen {
        let id = UUID()
        let listen: Listen
    }

    static let enabledDefaultsKey = "listenBrainzScrobblingEnabled"
    static let lastListenDefaultsKey = "listenBrainzLastListen"
    /// The most listens kept for retry while ListenBrainz cannot be reached, by default.
    static let defaultMaxPendingListens = 500

    private(set) var accountState: AccountState
    private(set) var connectionStatus: ConnectionStatus = .unchecked
    private(set) var lastListen: SubmittedListen?
    /// The track ListenBrainz accepted as playing now, while it is still the one playing.
    private(set) var playingNow: ListenTrack?
    private var queue: [QueuedListen] = []

    /// Listens waiting to be submitted, oldest first.
    var pendingListens: [Listen] { queue.map(\.listen) }

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledDefaultsKey) }
    }

    @ObservationIgnored private let client: ListenBrainzClient
    @ObservationIgnored private let accountStore: ListenBrainzAccountStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let maxPendingListens: Int
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var tracker = ListenTracker()
    @ObservationIgnored private var isSubmitting = false
    @ObservationIgnored private var isResubmissionRequested = false
    /// Identifies the newest playing-now event; older ones are not sent or shown.
    @ObservationIgnored private var playingNowGeneration = 0
    @ObservationIgnored private var playingNowTask: Task<Void, Never>?
    @ObservationIgnored private var logInTask: Task<Void, Never>?
    @ObservationIgnored private var samplingTask: Task<Void, Never>?

    /// - Parameter maxPendingListens: The most listens kept for retry; the oldest are dropped first.
    init(
        client: ListenBrainzClient,
        accountStore: ListenBrainzAccountStore,
        defaults: UserDefaults,
        maxPendingListens: Int = defaultMaxPendingListens
    ) {
        self.client = client
        self.accountStore = accountStore
        self.defaults = defaults
        self.maxPendingListens = maxPendingListens
        self.isEnabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
        self.lastListen = defaults.data(forKey: Self.lastListenDefaultsKey)
            .flatMap { try? JSONDecoder().decode(SubmittedListen.self, from: $0) }
        let session = accountStore.load().map { Session(account: $0) }
        self.session = session
        self.accountState = session.map { .loggedIn(username: $0.account.username) } ?? .loggedOut
    }

    /// The scrobbler for the running app, with its stored token being checked.
    /// Under unit or UI tests it has no network access and no keychain access.
    static func live(defaults: UserDefaults) -> ListenBrainzScrobbler {
        guard !UnitTestSupport.isActive, !UITestSupport.isActive else {
            return ListenBrainzScrobbler(
                client: ListenBrainzClient { _ in throw URLError(.notConnectedToInternet) },
                accountStore: InMemoryListenBrainzAccountStore(),
                defaults: defaults
            )
        }
        let scrobbler = ListenBrainzScrobbler(
            client: ListenBrainzClient(),
            accountStore: KeychainListenBrainzAccountStore(),
            defaults: defaults
        )
        Task { await scrobbler.verifyAccount() }
        return scrobbler
    }

    // MARK: - Playback

    /// Samples `coordinator` once a second for as long as the scrobbler exists.
    func startSampling(_ coordinator: PlaybackCoordinator) {
        samplingTask?.cancel()
        samplingTask = Task { [weak self, weak coordinator] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let coordinator else { return }
                self.observe(Self.sample(of: coordinator), at: Date())
            }
        }
    }

    /// Feeds one playback sample to the listen rules and sends the events they produce.
    func observe(_ sample: PlaybackSample?, at now: Date) {
        if let playingNow, playingNow.artist != sample?.track.artist || playingNow.title != sample?.track.title {
            self.playingNow = nil
        }
        let isReporting = isEnabled && session != nil
            && sample.map { ListenTracker.isReportable($0.track) } == true
        if !isReporting {
            playingNowGeneration += 1
            playingNow = nil
        }
        guard isEnabled, session != nil else {
            tracker = ListenTracker()
            return
        }
        for event in tracker.observe(sample, at: now) {
            switch event {
            case .playingNow(let track):
                enqueuePlayingNow(track)
            case .listen(let listen):
                queue.append(QueuedListen(listen: listen))
                if queue.count > maxPendingListens {
                    queue.removeFirst(queue.count - maxPendingListens)
                }
                Task { await submitPendingListens() }
            }
        }
    }

    /// The sample for the current local file, or nil when no local file plays.
    private static func sample(of coordinator: PlaybackCoordinator) -> PlaybackSample? {
        guard case .localTrack = coordinator.currentSource, let track = coordinator.currentTrack else {
            return nil
        }
        return PlaybackSample(
            trackID: track.id,
            track: listenTrack(for: track, playerDuration: coordinator.displayDuration),
            position: coordinator.displayTime,
            isPlaying: coordinator.isPlaying
        )
    }

    /// The reportable metadata of `track`. An artist or title that the playback
    /// pipeline filled in because a tag, or a CUE sheet `TITLE`, was missing or not
    /// loaded yet is empty here.
    /// `playerDuration` stands in when the track has no duration of its own.
    static func listenTrack(for track: Track, playerDuration: Double) -> ListenTrack {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return ListenTrack(
            artist: Track.fallbackArtists.contains(artist) ? "" : artist,
            title: title == track.url.lastPathComponent || track.cueSlice?.hasTitle == false ? "" : title,
            duration: track.duration > 0 ? track.duration : playerDuration
        )
    }

    /// Sends playing-now events one at a time, in order, skipping any that a
    /// newer event has replaced before its turn.
    private func enqueuePlayingNow(_ track: ListenTrack) {
        playingNowGeneration += 1
        let generation = playingNowGeneration
        let previous = playingNowTask
        playingNowTask = Task {
            await previous?.value
            await submitPlayingNow(track, generation: generation)
        }
    }

    private func submitPlayingNow(_ track: ListenTrack, generation: Int) async {
        guard generation == playingNowGeneration, let session else { return }
        do {
            try await client.submitPlayingNow(track, account: session.account)
        } catch {
            handle(error, while: "submitting Playing Now", in: session)
            return
        }
        guard self.session == session else { return }
        connectionStatus = .connected
        if generation == playingNowGeneration {
            playingNow = track
        }
        await submitPendingListens()
    }

    /// Submits queued listens in batches. Listens that fail stay queued
    /// and are retried after the next request that succeeds. A call made while
    /// a submission is running makes that submission run once more when it ends.
    func submitPendingListens() async {
        guard !isSubmitting else {
            isResubmissionRequested = true
            return
        }
        isSubmitting = true
        defer { isSubmitting = false }
        repeat {
            isResubmissionRequested = false
            await submitQueue()
        } while isResubmissionRequested
    }

    private func submitQueue() async {
        while let session, !queue.isEmpty {
            let batch = Array(queue.prefix(ListenBrainzClient.maxListensPerRequest))
            do {
                try await client.submit(batch.map(\.listen), account: session.account)
            } catch {
                handle(error, while: "submitting listens", in: session)
                return
            }
            guard self.session == session else { return }
            let submitted = Set(batch.map(\.id))
            queue.removeAll { submitted.contains($0.id) }
            connectionStatus = .connected
            if let newest = batch.last?.listen {
                recordLastListen(SubmittedListen(artist: newest.track.artist, title: newest.track.title, submittedAt: Date()))
            }
        }
    }

    private func recordLastListen(_ listen: SubmittedListen) {
        lastListen = listen
        defaults.set(try? JSONEncoder().encode(listen), forKey: Self.lastListenDefaultsKey)
    }

    /// Reports a failed request made for `session`; ignored once that session has ended.
    private func handle(_ error: Error, while action: String, in session: Session) {
        guard self.session == session else { return }
        AppLog.error(.scrobbling, "ListenBrainz error while \(action): \(error)")
        connectionStatus = .failed(message: Self.describe(error))
        if case ListenBrainzError.unauthorized = error {
            Task {
                do {
                    _ = try await client.account(forToken: session.account.token)
                } catch {
                    handleTokenCheckFailure(error, in: session)
                }
            }
        }
    }

    // MARK: - Account

    /// Checks the stored token with ListenBrainz and updates the connection status.
    /// Logs out when ListenBrainz no longer accepts the token.
    func verifyAccount() async {
        guard let session else { return }
        do {
            _ = try await client.account(forToken: session.account.token)
        } catch {
            handleTokenCheckFailure(error, in: session)
            return
        }
        guard self.session == session else { return }
        connectionStatus = .connected
        await submitPendingListens()
    }

    private func handleTokenCheckFailure(_ error: Error, in session: Session) {
        guard self.session == session else { return }
        AppLog.error(.scrobbling, "ListenBrainz token check failed: \(error)")
        if error as? ListenBrainzError == .invalidToken {
            logOut()
            connectionStatus = .failed(message: "ListenBrainz no longer accepts the token. Log in with the current one.")
        } else {
            connectionStatus = .failed(message: Self.describe(error))
        }
    }

    /// Checks `token` with ListenBrainz and, if it is valid, logs in with it.
    func logIn(token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        logInTask?.cancel()
        accountState = .validatingToken
        connectionStatus = .unchecked
        logInTask = Task {
            do {
                let account = try await client.account(forToken: token)
                try Task.checkCancellation()
                accountStore.save(account)
                session = Session(account: account)
                accountState = .loggedIn(username: account.username)
                connectionStatus = .connected
                await submitPendingListens()
            } catch is CancellationError {
                return
            } catch {
                AppLog.error(.scrobbling, "ListenBrainz login failed: \(error)")
                accountState = .loggedOut
                connectionStatus = .failed(
                    message: error as? ListenBrainzError == .invalidToken
                        ? "ListenBrainz did not accept this token."
                        : Self.describe(error)
                )
            }
        }
    }

    /// Forgets the account and drops listens that were not submitted.
    func logOut() {
        logInTask?.cancel()
        logInTask = nil
        accountStore.clear()
        session = nil
        queue.removeAll()
        tracker = ListenTracker()
        playingNow = nil
        playingNowGeneration += 1
        accountState = .loggedOut
        connectionStatus = .unchecked
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case ListenBrainzError.rateLimited:
            return "ListenBrainz is limiting requests. MacAmp will retry later."
        case ListenBrainzError.requestFailed(let status, let message):
            return message ?? "ListenBrainz returned HTTP \(status)."
        case ListenBrainzError.unauthorized(let message):
            return message ?? "ListenBrainz refused the request."
        case let urlError as URLError:
            return urlError.localizedDescription
        default:
            return "ListenBrainz returned an unexpected response."
        }
    }
}
