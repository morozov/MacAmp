import Foundation

enum ListenBrainzError: Error, Equatable {
    /// Token validation found the user token invalid.
    case invalidToken
    /// The server refused a request with HTTP 401.
    case unauthorized(message: String?)
    case rateLimited
    case requestFailed(status: Int, message: String?)
    case unreadableResponse
}

/// A ListenBrainz user, identified by the token from their settings page.
struct ListenBrainzAccount: Codable, Equatable, Sendable {
    let username: String
    let token: String
}

/// Calls the ListenBrainz web service.
struct ListenBrainzClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let apiRoot = URL(string: "https://api.listenbrainz.org/1/")!
    static let tokenPageURL = URL(string: "https://listenbrainz.org/settings/")!
    static let maxListensPerRequest = 100
    /// The longest `duration_ms` ListenBrainz accepts.
    static let maxDurationMilliseconds = 2_073_600_000.0

    let userAgent: String
    let transport: Transport

    init(
        userAgent: String = Self.defaultUserAgent,
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.userAgent = userAgent
        self.transport = transport
    }

    static var defaultUserAgent: String {
        "MacAmp/\(appVersion) ( https://github.com/hfyeomans/MacAmp )"
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }

    /// Returns the account that `token` belongs to. Throws `invalidToken` when the server does not accept it.
    func account(forToken token: String) async throws -> ListenBrainzAccount {
        var request = makeRequest(path: "validate-token", token: token)
        request.httpMethod = "GET"
        let data = try await send(request)
        guard let response = try? JSONDecoder().decode(TokenValidation.self, from: data) else {
            throw ListenBrainzError.unreadableResponse
        }
        guard response.valid, let username = response.userName else {
            throw ListenBrainzError.invalidToken
        }
        return ListenBrainzAccount(username: username, token: token)
    }

    func submitPlayingNow(_ track: ListenTrack, account: ListenBrainzAccount) async throws {
        try await submit(Submission(listenType: "playing_now", payload: [Payload(track: track, listenedAt: nil)]), account: account)
    }

    /// Submits up to `maxListensPerRequest` listens in one request.
    func submit(_ listens: [Listen], account: ListenBrainzAccount) async throws {
        precondition(!listens.isEmpty && listens.count <= Self.maxListensPerRequest)
        let payload = listens.map { Payload(track: $0.track, listenedAt: Int($0.listenedAt.timeIntervalSince1970)) }
        try await submit(Submission(listenType: listens.count == 1 ? "single" : "import", payload: payload), account: account)
    }

    private func submit(_ submission: Submission, account: ListenBrainzAccount) async throws {
        var request = makeRequest(path: "submit-listens", token: account.token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(submission)
        _ = try await send(request)
    }

    private func makeRequest(path: String, token: String) -> URLRequest {
        var request = URLRequest(url: Self.apiRoot.appendingPathComponent(path))
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            return data
        default:
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            switch status {
            case 401: throw ListenBrainzError.unauthorized(message: message)
            case 429: throw ListenBrainzError.rateLimited
            default: throw ListenBrainzError.requestFailed(status: status, message: message)
            }
        }
    }

    // MARK: - Wire format

    private struct TokenValidation: Decodable {
        let valid: Bool
        let userName: String?

        private enum CodingKeys: String, CodingKey {
            case valid
            case userName = "user_name"
        }
    }

    private struct ErrorBody: Decodable {
        let error: String?
    }

    private struct Submission: Encodable {
        let listenType: String
        let payload: [Payload]

        private enum CodingKeys: String, CodingKey {
            case listenType = "listen_type"
            case payload
        }
    }

    private struct Payload: Encodable {
        let track: ListenTrack
        /// Omitted for `playing_now`.
        let listenedAt: Int?

        private enum CodingKeys: String, CodingKey {
            case listenedAt = "listened_at"
            case trackMetadata = "track_metadata"
        }

        private enum TrackKeys: String, CodingKey {
            case artistName = "artist_name"
            case trackName = "track_name"
            case additionalInfo = "additional_info"
        }

        private enum InfoKeys: String, CodingKey {
            case mediaPlayer = "media_player"
            case submissionClient = "submission_client"
            case submissionClientVersion = "submission_client_version"
            case durationMs = "duration_ms"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(listenedAt, forKey: .listenedAt)
            var metadata = container.nestedContainer(keyedBy: TrackKeys.self, forKey: .trackMetadata)
            try metadata.encode(track.artist, forKey: .artistName)
            try metadata.encode(track.title, forKey: .trackName)
            var info = metadata.nestedContainer(keyedBy: InfoKeys.self, forKey: .additionalInfo)
            try info.encode("MacAmp", forKey: .mediaPlayer)
            try info.encode("MacAmp", forKey: .submissionClient)
            try info.encode(ListenBrainzClient.appVersion, forKey: .submissionClientVersion)
            let durationMilliseconds = (track.duration * 1000).rounded()
            if durationMilliseconds > 0, durationMilliseconds <= ListenBrainzClient.maxDurationMilliseconds {
                try info.encode(Int(durationMilliseconds), forKey: .durationMs)
            }
        }
    }
}
