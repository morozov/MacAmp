import Foundation
import Synchronization
import Testing
@testable import MacAmp

@Suite("ListenBrainz client")
struct ListenBrainzClientTests {
    static let account = ListenBrainzAccount(username: "listener", token: "tok")

    static func respond(_ status: Int, _ body: String) -> ListenBrainzClient.Transport {
        { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func json(_ request: URLRequest) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    }

    @Test("A valid token resolves to its user")
    func validToken() async throws {
        let captured = Mutex<URLRequest?>(nil)
        let client = ListenBrainzClient(userAgent: "Test/1") { request in
            captured.withLock { $0 = request }
            return try await Self.respond(200, #"{"code":200,"message":"Token valid.","valid":true,"user_name":"listener"}"#)(request)
        }
        let account = try await client.account(forToken: "tok")
        #expect(account == Self.account)
        let request = try #require(captured.withLock { $0 })
        #expect(request.url?.absoluteString == "https://api.listenbrainz.org/1/validate-token")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Token tok")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Test/1")
    }

    @Test("An invalid token throws invalidToken")
    func invalidToken() async {
        let client = ListenBrainzClient(transport: Self.respond(200, #"{"code":200,"message":"Token invalid.","valid":false}"#))
        await #expect(throws: ListenBrainzError.invalidToken) {
            _ = try await client.account(forToken: "bad")
        }
    }

    @Test("A single listen is submitted with its start time and metadata")
    func singleListen() async throws {
        let captured = Mutex<URLRequest?>(nil)
        let client = ListenBrainzClient { request in
            captured.withLock { $0 = request }
            return try await Self.respond(200, #"{"status":"ok"}"#)(request)
        }
        let listen = Listen(
            track: ListenTrack(artist: "Artist", title: "Titlé", duration: 200.4),
            listenedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try await client.submit([listen], account: Self.account)

        let request = try #require(captured.withLock { $0 })
        #expect(request.url?.absoluteString == "https://api.listenbrainz.org/1/submit-listens")
        #expect(request.httpMethod == "POST")
        let body = try Self.json(request)
        #expect(body["listen_type"] as? String == "single")
        let payload = try #require((body["payload"] as? [[String: Any]])?.first)
        #expect(payload["listened_at"] as? Int == 1_700_000_000)
        let metadata = try #require(payload["track_metadata"] as? [String: Any])
        #expect(metadata["artist_name"] as? String == "Artist")
        #expect(metadata["track_name"] as? String == "Titlé")
        let info = try #require(metadata["additional_info"] as? [String: Any])
        #expect(info["duration_ms"] as? Int == 200_400)
        #expect(info["submission_client"] as? String == "MacAmp")
    }

    @Test("A duration ListenBrainz cannot accept is left out", arguments: [Double.greatestFiniteMagnitude, .infinity, .nan, 3_000_000])
    func unrepresentableDuration(duration: Double) async throws {
        let captured = Mutex<URLRequest?>(nil)
        let client = ListenBrainzClient { request in
            captured.withLock { $0 = request }
            return try await Self.respond(200, #"{"status":"ok"}"#)(request)
        }
        try await client.submitPlayingNow(ListenTrack(artist: "A", title: "T", duration: duration), account: Self.account)
        let body = try Self.json(try #require(captured.withLock { $0 }))
        let payload = try #require((body["payload"] as? [[String: Any]])?.first)
        let metadata = try #require(payload["track_metadata"] as? [String: Any])
        #expect((metadata["additional_info"] as? [String: Any])?["duration_ms"] == nil)
    }

    @Test("Several listens are submitted as an import")
    func importListens() async throws {
        let captured = Mutex<URLRequest?>(nil)
        let client = ListenBrainzClient { request in
            captured.withLock { $0 = request }
            return try await Self.respond(200, #"{"status":"ok"}"#)(request)
        }
        let listen = Listen(track: ListenTrack(artist: "A", title: "T", duration: 0), listenedAt: Date())
        try await client.submit([listen, listen], account: Self.account)
        let body = try Self.json(try #require(captured.withLock { $0 }))
        #expect(body["listen_type"] as? String == "import")
        #expect((body["payload"] as? [Any])?.count == 2)
    }

    @Test("Playing now omits the listen time")
    func playingNow() async throws {
        let captured = Mutex<URLRequest?>(nil)
        let client = ListenBrainzClient { request in
            captured.withLock { $0 = request }
            return try await Self.respond(200, #"{"status":"ok"}"#)(request)
        }
        try await client.submitPlayingNow(ListenTrack(artist: "A", title: "T", duration: 0), account: Self.account)
        let body = try Self.json(try #require(captured.withLock { $0 }))
        #expect(body["listen_type"] as? String == "playing_now")
        let payload = try #require((body["payload"] as? [[String: Any]])?.first)
        #expect(payload["listened_at"] == nil)
        let metadata = try #require(payload["track_metadata"] as? [String: Any])
        #expect((metadata["additional_info"] as? [String: Any])?["duration_ms"] == nil)
    }

    @Test("HTTP errors map to client errors", arguments: [
        (401, ListenBrainzError.unauthorized(message: "bad listen")),
        (429, ListenBrainzError.rateLimited),
        (400, ListenBrainzError.requestFailed(status: 400, message: "bad listen")),
    ])
    func httpErrors(status: Int, expected: ListenBrainzError) async {
        let client = ListenBrainzClient(transport: Self.respond(status, #"{"code":\#(status),"error":"bad listen"}"#))
        await #expect(throws: expected) {
            try await client.submitPlayingNow(ListenTrack(artist: "A", title: "T", duration: 0), account: Self.account)
        }
    }
}

@Suite("Listen tracker")
struct ListenTrackerTests {
    let trackID = UUID()
    let start = Date(timeIntervalSince1970: 1_000)

    func sample(
        _ id: UUID? = nil,
        duration: Double = 200,
        position: Double = 0,
        playing: Bool = true,
        title: String = "Title"
    ) -> PlaybackSample {
        PlaybackSample(
            trackID: id ?? trackID,
            track: ListenTrack(artist: "Artist", title: title, duration: duration),
            position: position,
            isPlaying: playing
        )
    }

    /// Feeds one sample per second from `from` to `to` seconds after `start`.
    func play(
        _ tracker: inout ListenTracker,
        from: Int,
        to: Int,
        _ make: (Int) -> PlaybackSample?
    ) -> [ListenEvent] {
        (from...to).flatMap { second in
            tracker.observe(make(second), at: start.addingTimeInterval(TimeInterval(second)))
        }
    }

    @Test("A play reports Playing Now, then a listen at half the duration")
    func listenAtHalf() {
        var tracker = ListenTracker()
        let track = ListenTrack(artist: "Artist", title: "Title", duration: 200)
        #expect(play(&tracker, from: 0, to: 99) { sample(position: Double($0)) } == [.playingNow(track)])
        #expect(play(&tracker, from: 100, to: 100) { sample(position: Double($0)) } == [
            .listen(Listen(track: track, listenedAt: start)),
        ])
        #expect(play(&tracker, from: 101, to: 200) { sample(position: Double($0)) }.isEmpty)
    }

    @Test("Long tracks count as a listen after four minutes")
    func listenAtFourMinutes() {
        var tracker = ListenTracker()
        #expect(play(&tracker, from: 0, to: 239) { sample(duration: 3600, position: Double($0)) }.count == 1)
        #expect(play(&tracker, from: 240, to: 240) { sample(duration: 3600, position: Double($0)) }.count == 1)
    }

    @Test("Tracks of 30 seconds or shorter report Playing Now but never a listen")
    func shortTracks() {
        var tracker = ListenTracker()
        #expect(play(&tracker, from: 0, to: 30) { sample(duration: 30, position: Double($0)) }.count == 1)
    }

    @Test("Paused time does not count")
    func pausedTimeIgnored() {
        var tracker = ListenTracker()
        var events = play(&tracker, from: 0, to: 50) { sample(position: Double($0)) }
        events += play(&tracker, from: 51, to: 500) { _ in sample(position: 50, playing: false) }
        #expect(events.count == 1)
        events += play(&tracker, from: 501, to: 551) { sample(position: Double($0 - 451)) }
        #expect(events.count == 2)
    }

    @Test("A suspension gap adds no listening time, even just below the threshold")
    func suspensionGapIgnored() {
        var tracker = ListenTracker()
        _ = play(&tracker, from: 0, to: 95) { sample(position: Double($0)) }
        #expect(tracker.observe(sample(position: 1095), at: start.addingTimeInterval(1095)).isEmpty)
        let events = play(&tracker, from: 1096, to: 1100) { sample(position: Double($0)) }
        #expect(events == [.listen(Listen(track: ListenTrack(artist: "Artist", title: "Title", duration: 200), listenedAt: start))])
    }

    @Test("Changing tracks starts a new play")
    func trackChange() {
        var tracker = ListenTracker()
        _ = play(&tracker, from: 0, to: 10) { sample(position: Double($0)) }
        let events = tracker.observe(sample(UUID(), title: "Next"), at: start.addingTimeInterval(11))
        #expect(events == [.playingNow(ListenTrack(artist: "Artist", title: "Next", duration: 200))])
    }

    @Test("Restarting the same track after its listen starts a new play")
    func repeatOne() {
        var tracker = ListenTracker()
        _ = play(&tracker, from: 0, to: 199) { sample(position: Double($0)) }
        let events = play(&tracker, from: 200, to: 300) { sample(position: Double($0 - 200)) }
        #expect(events.count == 2)
        #expect(events.first == .playingNow(ListenTrack(artist: "Artist", title: "Title", duration: 200)))
    }

    @Test("Seeking back before the listen keeps the original start time")
    func seekBackBeforeListen() {
        var tracker = ListenTracker()
        _ = play(&tracker, from: 0, to: 50) { sample(position: Double($0)) }
        let events = play(&tracker, from: 51, to: 100) { sample(position: Double($0 - 51)) }
        #expect(events == [.listen(Listen(track: ListenTrack(artist: "Artist", title: "Title", duration: 200), listenedAt: start))])
    }

    @Test("Metadata that arrives during the play updates Playing Now")
    func metadataUpdate() {
        var tracker = ListenTracker()
        _ = tracker.observe(sample(duration: 0), at: start)
        let events = tracker.observe(sample(duration: 200), at: start.addingTimeInterval(1))
        #expect(events == [.playingNow(ListenTrack(artist: "Artist", title: "Title", duration: 200))])
    }

    @Test("Tracks without an artist are not reported")
    func untaggedIgnored() {
        var tracker = ListenTracker()
        let events = play(&tracker, from: 0, to: 200) { second in
            PlaybackSample(
                trackID: trackID,
                track: ListenTrack(artist: "", title: "Title", duration: 200),
                position: Double(second),
                isPlaying: true
            )
        }
        #expect(events.isEmpty)
    }

    @Test("Stopping and playing again starts a new play")
    func stopThenPlay() {
        var tracker = ListenTracker()
        _ = play(&tracker, from: 0, to: 5) { sample(position: Double($0)) }
        #expect(tracker.observe(nil, at: start.addingTimeInterval(6)).isEmpty)
        #expect(tracker.observe(sample(), at: start.addingTimeInterval(7)).count == 1)
    }
}

@MainActor
@Suite("ListenBrainz scrobbler")
struct ListenBrainzScrobblerTests {
    func makeScrobbler(
        account: ListenBrainzAccount? = ListenBrainzClientTests.account,
        maxPendingListens: Int = ListenBrainzScrobbler.defaultMaxPendingListens,
        transport: @escaping ListenBrainzClient.Transport = { _ in throw URLError(.notConnectedToInternet) }
    ) -> (ListenBrainzScrobbler, UserDefaults) {
        let suite = "ListenBrainzScrobblerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let scrobbler = ListenBrainzScrobbler(
            client: ListenBrainzClient(transport: transport),
            accountStore: InMemoryListenBrainzAccountStore(account: account),
            defaults: defaults,
            maxPendingListens: maxPendingListens
        )
        return (scrobbler, defaults)
    }

    @Test("A stored account restores the logged-in state")
    func restoresAccount() {
        let (scrobbler, _) = makeScrobbler()
        #expect(scrobbler.accountState == .loggedIn(username: "listener"))
        #expect(scrobbler.isEnabled)
    }

    @Test("The enabled setting persists")
    func enabledPersists() {
        let (scrobbler, defaults) = makeScrobbler()
        scrobbler.isEnabled = false
        #expect(defaults.bool(forKey: ListenBrainzScrobbler.enabledDefaultsKey) == false)
    }

    @Test("Logging in with a valid token stores the account")
    func logIn() async throws {
        let (scrobbler, _) = makeScrobbler(
            account: nil,
            transport: ListenBrainzClientTests.respond(200, #"{"valid":true,"user_name":"listener"}"#)
        )
        scrobbler.logIn(token: " tok ")
        try await waitUntil { scrobbler.accountState != .validatingToken }
        #expect(scrobbler.accountState == .loggedIn(username: "listener"))
    }

    @Test("Logging in with a rejected token reports it")
    func logInRejected() async throws {
        let (scrobbler, _) = makeScrobbler(
            account: nil,
            transport: ListenBrainzClientTests.respond(200, #"{"valid":false}"#)
        )
        scrobbler.logIn(token: "bad")
        try await waitUntil { scrobbler.accountState != .validatingToken }
        #expect(scrobbler.accountState == .loggedOut)
        #expect(scrobbler.connectionStatus == .failed(message: "ListenBrainz did not accept this token."))
    }

    @Test("A failed submission keeps the listen queued")
    func failedSubmissionKeepsQueue() async {
        let (scrobbler, _) = makeScrobbler()
        feedFullPlay(scrobbler)
        await scrobbler.submitPendingListens()
        #expect(scrobbler.pendingListens.count == 1)
        #expect(scrobbler.connectionStatus == .failed(message: URLError(.notConnectedToInternet).localizedDescription))
    }

    @Test("A successful submission empties the queue and records the last listen")
    func successfulSubmission() async throws {
        let (scrobbler, defaults) = makeScrobbler(transport: ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#))
        feedFullPlay(scrobbler)
        await scrobbler.submitPendingListens()
        #expect(scrobbler.pendingListens.isEmpty)
        #expect(scrobbler.connectionStatus == .connected)
        let lastListen = try #require(scrobbler.lastListen)
        #expect(lastListen.artist == "Artist" && lastListen.title == "Title")

        let relaunched = ListenBrainzScrobbler(
            client: ListenBrainzClient { _ in throw URLError(.notConnectedToInternet) },
            accountStore: InMemoryListenBrainzAccountStore(),
            defaults: defaults
        )
        #expect(relaunched.lastListen == lastListen)
    }

    @Test("Verifying a valid stored token reports connected and retries queued listens")
    func verifyAccountRetriesQueue() async throws {
        let failing = Mutex(true)
        let (scrobbler, _) = makeScrobbler { request in
            if failing.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            if request.url?.lastPathComponent == "validate-token" {
                return try await ListenBrainzClientTests.respond(200, #"{"valid":true,"user_name":"listener"}"#)(request)
            }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        feedFullPlay(scrobbler)
        await scrobbler.submitPendingListens()
        #expect(scrobbler.pendingListens.count == 1)

        failing.withLock { $0 = false }
        await scrobbler.verifyAccount()
        try await waitUntil { scrobbler.pendingListens.isEmpty }
        #expect(scrobbler.connectionStatus == .connected)
    }

    @Test("A flush requested during a failing submission runs once that submission ends")
    func flushDuringSubmission() async throws {
        let failing = Mutex(true)
        let (scrobbler, _) = makeScrobbler { request in
            if failing.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(200))
                throw URLError(.timedOut)
            }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        feedFullPlay(scrobbler)
        try await Task.sleep(for: .milliseconds(50))
        failing.withLock { $0 = false }
        await scrobbler.submitPendingListens()
        try await waitUntil { scrobbler.pendingListens.isEmpty }
    }

    @Test("Trimming the queue during a submission keeps the listens that were not sent")
    func trimmingDuringSubmission() async throws {
        let submitted = Mutex<[String]>([])
        let (scrobbler, _) = makeScrobbler(maxPendingListens: 2) { request in
            let titles = Self.listenTitles(in: request)
            if titles == ["First"] {
                try await Task.sleep(for: .milliseconds(200))
            }
            submitted.withLock { $0 += titles }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        feedFullPlay(scrobbler, title: "First")
        try await Task.sleep(for: .milliseconds(50))
        feedFullPlay(scrobbler, title: "Second", startingAt: 1_000)
        feedFullPlay(scrobbler, title: "Third", startingAt: 2_000)
        try await waitUntil { scrobbler.pendingListens.isEmpty }
        #expect(submitted.withLock { $0 }.sorted() == ["First", "Second", "Third"])
    }

    @Test("A failure of a submission made before logging out and in again does not mark the new session")
    func staleSessionFailure() async throws {
        let gate = Mutex(true)
        let (scrobbler, _) = makeScrobbler { request in
            if request.url?.lastPathComponent == "validate-token" {
                return try await ListenBrainzClientTests.respond(200, #"{"valid":true,"user_name":"listener"}"#)(request)
            }
            if Self.listenTitles(in: request) == ["Old"] {
                while gate.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                return try await ListenBrainzClientTests.respond(401, #"{"code":401,"error":"Refused."}"#)(request)
            }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        feedFullPlay(scrobbler, title: "Old")
        try await Task.sleep(for: .milliseconds(50))
        scrobbler.logOut()
        scrobbler.logIn(token: "tok")
        try await waitUntil { scrobbler.accountState == .loggedIn(username: "listener") }
        gate.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(100))
        #expect(scrobbler.connectionStatus == .connected)
    }

    @Test("A Playing Now response that arrives after a newer track started does not replace it")
    func latePlayingNowResponse() async throws {
        let sent = Mutex<[String]>([])
        let (scrobbler, _) = makeScrobbler { request in
            let title = Self.playingNowTitle(in: request)
            if title != nil {
                try await Task.sleep(for: .milliseconds(200))
            }
            if let title { sent.withLock { $0.append(title) } }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        let start = Date(timeIntervalSince1970: 1_000)
        let later = ListenTrack(artist: "Artist", title: "Later", duration: 200)
        scrobbler.observe(
            PlaybackSample(trackID: UUID(), track: ListenTrack(artist: "Artist", title: "Earlier", duration: 200), position: 0, isPlaying: true),
            at: start
        )
        try await Task.sleep(for: .milliseconds(50))
        scrobbler.observe(PlaybackSample(trackID: UUID(), track: later, position: 0, isPlaying: true), at: start.addingTimeInterval(1))
        try await waitUntil { sent.withLock { $0 } == ["Earlier"] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(scrobbler.playingNow == nil)
        try await waitUntil { sent.withLock { $0 }.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.withLock { $0 } == ["Earlier", "Later"])
        #expect(scrobbler.playingNow == later)
    }

    @Test("Stopping playback cancels a queued Playing Now and ignores a late response")
    func stopCancelsPlayingNow() async throws {
        let sent = Mutex<[String]>([])
        let (scrobbler, _) = makeScrobbler { request in
            if let title = Self.playingNowTitle(in: request) {
                sent.withLock { $0.append(title) }
                try await Task.sleep(for: .milliseconds(200))
            }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        let start = Date(timeIntervalSince1970: 1_000)
        scrobbler.observe(
            PlaybackSample(trackID: UUID(), track: ListenTrack(artist: "Artist", title: "First", duration: 200), position: 0, isPlaying: true),
            at: start
        )
        try await waitUntil { sent.withLock { $0 } == ["First"] }
        scrobbler.observe(
            PlaybackSample(trackID: UUID(), track: ListenTrack(artist: "Artist", title: "Second", duration: 200), position: 0, isPlaying: true),
            at: start.addingTimeInterval(1)
        )
        scrobbler.observe(nil, at: start.addingTimeInterval(2))
        try await Task.sleep(for: .milliseconds(400))
        #expect(sent.withLock { $0 } == ["First"])
        #expect(scrobbler.playingNow == nil)
    }

    @Test("A CUE track whose sheet gives no title is not reported")
    func untitledCueTrack() {
        let slice = CueSlice(startTime: 0, duration: 200, cueSheetURL: URL(fileURLWithPath: "/music/album.cue"), trackNumber: 2, hasTitle: false)
        let track = Track(url: URL(fileURLWithPath: "/music/album.flac"), title: "Album", artist: "Artist", duration: 200, cueSlice: slice)
        #expect(ListenBrainzScrobbler.listenTrack(for: track, playerDuration: 0).title.isEmpty)
    }

    @Test("A Playing Now event replaced before its turn is not sent")
    func replacedPlayingNowSkipped() async throws {
        let sent = Mutex<[String]>([])
        let (scrobbler, _) = makeScrobbler { request in
            if let title = Self.playingNowTitle(in: request) { sent.withLock { $0.append(title) } }
            return try await ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#)(request)
        }
        let start = Date(timeIntervalSince1970: 1_000)
        for (offset, title) in ["First", "Second"].enumerated() {
            scrobbler.observe(
                PlaybackSample(trackID: UUID(), track: ListenTrack(artist: "Artist", title: title, duration: 200), position: 0, isPlaying: true),
                at: start.addingTimeInterval(TimeInterval(offset))
            )
        }
        try await waitUntil { scrobbler.playingNow != nil }
        #expect(sent.withLock { $0 } == ["Second"])
    }

    @Test("Metadata the playback pipeline filled in is not reported", arguments: [
        (Track.loadingArtist, "Song", "", "Song"),
        (Track.unknownArtist, "Song", "", "Song"),
        (Track.unreadableArtist, "Song", "", "Song"),
        ("Artist", "song.mp3", "Artist", ""),
        (" Artist ", " Song ", "Artist", "Song"),
    ])
    func fallbackMetadata(artist: String, title: String, expectedArtist: String, expectedTitle: String) {
        let track = Track(url: URL(fileURLWithPath: "/music/song.mp3"), title: title, artist: artist, duration: 0)
        let listenTrack = ListenBrainzScrobbler.listenTrack(for: track, playerDuration: 180)
        #expect(listenTrack == ListenTrack(artist: expectedArtist, title: expectedTitle, duration: 180))
    }

    @Test("Verifying a revoked stored token logs the user out")
    func verifyAccountRevoked() async {
        let (scrobbler, _) = makeScrobbler(transport: ListenBrainzClientTests.respond(200, #"{"valid":false}"#))
        await scrobbler.verifyAccount()
        #expect(scrobbler.accountState == .loggedOut)
        #expect(scrobbler.connectionStatus == .failed(
            message: "ListenBrainz no longer accepts the token. Log in with the current one."
        ))
    }

    @Test("A refused submission with a revoked token logs the user out and drops the queue")
    func revokedTokenLogsOut() async throws {
        let (scrobbler, _) = makeScrobbler(transport: Self.refuseSubmissions(tokenValid: false))
        feedFullPlay(scrobbler)
        await scrobbler.submitPendingListens()
        try await waitUntil { scrobbler.accountState == .loggedOut }
        #expect(scrobbler.pendingListens.isEmpty)
    }

    @Test("A refused submission with a valid token keeps the account and shows the reason")
    func refusedSubmissionKeepsValidAccount() async throws {
        let (scrobbler, _) = makeScrobbler(transport: Self.refuseSubmissions(tokenValid: true))
        feedFullPlay(scrobbler)
        await scrobbler.submitPendingListens()
        try await Task.sleep(for: .milliseconds(100))
        #expect(scrobbler.accountState == .loggedIn(username: "listener"))
        #expect(scrobbler.pendingListens.count == 1)
        #expect(scrobbler.connectionStatus == .failed(message: "Refused."))
    }

    /// Answers 401 to submissions and the given validity to token checks.
    static func refuseSubmissions(tokenValid: Bool) -> ListenBrainzClient.Transport {
        { request in
            if request.url?.lastPathComponent == "validate-token" {
                return try await ListenBrainzClientTests.respond(200, #"{"valid":\#(tokenValid),"user_name":"listener"}"#)(request)
            }
            return try await ListenBrainzClientTests.respond(401, #"{"code":401,"error":"Refused."}"#)(request)
        }
    }

    @Test("An accepted Playing Now shows until playback stops")
    func playingNowLifecycle() async throws {
        let (scrobbler, _) = makeScrobbler(transport: ListenBrainzClientTests.respond(200, #"{"status":"ok"}"#))
        let track = ListenTrack(artist: "Artist", title: "Title", duration: 200)
        let start = Date(timeIntervalSince1970: 1_000)
        scrobbler.observe(PlaybackSample(trackID: UUID(), track: track, position: 0, isPlaying: true), at: start)
        try await waitUntil { scrobbler.playingNow != nil }
        #expect(scrobbler.playingNow == track)
        scrobbler.observe(nil, at: start.addingTimeInterval(1))
        #expect(scrobbler.playingNow == nil)
    }

    @Test("Nothing is queued while submission is disabled")
    func disabledIgnoresPlayback() {
        let (scrobbler, _) = makeScrobbler()
        scrobbler.isEnabled = false
        feedFullPlay(scrobbler)
        #expect(scrobbler.pendingListens.isEmpty)
    }

    /// Plays one 200-second track far enough to queue it as a listen.
    private func feedFullPlay(_ scrobbler: ListenBrainzScrobbler, title: String = "Title", startingAt offset: TimeInterval = 0) {
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_000 + offset)
        for second in 0...100 {
            scrobbler.observe(
                PlaybackSample(
                    trackID: id,
                    track: ListenTrack(artist: "Artist", title: title, duration: 200),
                    position: Double(second),
                    isPlaying: true
                ),
                at: start.addingTimeInterval(TimeInterval(second))
            )
        }
    }

    /// Track titles of the listens in a `submit-listens` request; empty for other requests.
    nonisolated static func listenTitles(in request: URLRequest) -> [String] {
        guard request.url?.lastPathComponent == "submit-listens",
              let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
              body["listen_type"] as? String != "playing_now",
              let payload = body["payload"] as? [[String: Any]] else { return [] }
        return payload.compactMap { ($0["track_metadata"] as? [String: Any])?["track_name"] as? String }
    }

    /// Track title of a `playing_now` request, or nil for other requests.
    nonisolated static func playingNowTitle(in request: URLRequest) -> String? {
        guard let body = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
              body["listen_type"] as? String == "playing_now",
              let payload = body["payload"] as? [[String: Any]] else { return nil }
        return (payload.first?["track_metadata"] as? [String: Any])?["track_name"] as? String
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}
