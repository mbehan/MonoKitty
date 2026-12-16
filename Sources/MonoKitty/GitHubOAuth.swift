import Foundation

public struct GitHubDeviceAuthorization: Sendable {
    public let deviceCode: String
    public let userCode: String
    public let verificationURL: URL
    public let expiresAt: Date
    public let pollingInterval: TimeInterval
}

public struct GitHubOAuthCredentials: Codable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let accessTokenExpiresAt: Date?
    public let refreshTokenExpiresAt: Date?

    fileprivate init(response: TokenResponse, now: Date) {
        accessToken = response.accessToken ?? ""
        refreshToken = response.refreshToken
        accessTokenExpiresAt = response.expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }
        refreshTokenExpiresAt = response.refreshTokenExpiresIn.map { now.addingTimeInterval(TimeInterval($0)) }
    }

    /// Indicates whether the access token is expired or will expire within five minutes.
    public var shouldRefresh: Bool {
        accessTokenExpiresAt.map { $0 <= Date().addingTimeInterval(300) } ?? false
    }
}

public enum GitHubOAuthError: LocalizedError, Sendable {
    case accessDenied, deviceCodeExpired, invalidResponse, missingClientID, notAuthenticated, refreshTokenInvalid, sessionExpired
    case keychain(Int32)
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .accessDenied: "GitHub authorization was denied."
        case .deviceCodeExpired: "The sign-in code expired. Please try again."
        case .invalidResponse: "GitHub returned an invalid authentication response."
        case .keychain(let status): "The credentials could not be stored securely (\(status))."
        case .missingClientID: "A GitHub OAuth client ID is required."
        case .notAuthenticated: "Sign in to GitHub to continue."
        case .refreshTokenInvalid: "Your GitHub session has expired. Please sign in again."
        case .server(let message): message
        case .sessionExpired: "Your GitHub session has expired. Please sign in again."
        }
    }
}

public struct GitHubOAuthClient: Sendable {
    private let clientID: String
    private let transport: any GitHubTransport

    /// Creates an OAuth client for a GitHub app with Device Flow enabled.
    ///
    /// - Parameters:
    ///   - clientID: The public client ID of the GitHub OAuth app.
    ///   - transport: The HTTP transport to use for OAuth requests.
    public init(clientID: String, transport: any GitHubTransport = URLSessionTransport()) {
        self.clientID = clientID
        self.transport = transport
    }

    /// Starts GitHub's Device Flow authorization process.
    ///
    /// Present the returned user code and verification URL to the user, then pass the
    /// authorization value to ``pollForCredentials(_:)``.
    ///
    /// - Returns: The code, verification URL, expiry date, and required polling interval.
    public func requestDeviceAuthorization() async throws -> GitHubDeviceAuthorization {
        try validateConfiguration()
        let response: DeviceCodeResponse = try await post(
            url: URL(string: "https://github.com/login/device/code")!,
            parameters: ["client_id": clientID, "scope": "repo offline_access"]
        )
        if let error = response.error { throw GitHubOAuthError.server(response.errorDescription ?? error) }
        guard let deviceCode = response.deviceCode, let userCode = response.userCode,
              let verificationURI = response.verificationURI, let verificationURL = URL(string: verificationURI),
              let expiresIn = response.expiresIn, let interval = response.interval else {
            throw GitHubOAuthError.invalidResponse
        }
        return .init(deviceCode: deviceCode, userCode: userCode, verificationURL: verificationURL,
                     expiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)), pollingInterval: TimeInterval(interval))
    }

    /// Waits for the user to complete a Device Flow authorization.
    ///
    /// The method observes GitHub's polling interval and returns after authorization,
    /// cancellation, denial, or expiry.
    ///
    /// - Parameter authorization: The value returned by ``requestDeviceAuthorization()``.
    /// - Returns: Credentials suitable for secure persistence and API requests.
    public func pollForCredentials(_ authorization: GitHubDeviceAuthorization) async throws -> GitHubOAuthCredentials {
        var interval = authorization.pollingInterval
        while Date() < authorization.expiresAt {
            try await Task.sleep(for: .seconds(interval))
            let response: TokenResponse = try await post(url: URL(string: "https://github.com/login/oauth/access_token")!, parameters: [
                "client_id": clientID,
                "device_code": authorization.deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
            ])
            if response.accessToken != nil { return GitHubOAuthCredentials(response: response, now: .now) }
            switch response.error {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied": throw GitHubOAuthError.accessDenied
            case "expired_token": throw GitHubOAuthError.deviceCodeExpired
            default: throw GitHubOAuthError.server(response.errorDescription ?? response.error ?? "GitHub sign-in failed.")
            }
        }
        throw GitHubOAuthError.deviceCodeExpired
    }

    /// Exchanges a refresh token for updated GitHub OAuth credentials.
    ///
    /// - Parameter refreshToken: A refresh token from previously issued credentials.
    /// - Returns: The replacement access and refresh credentials.
    public func refreshCredentials(using refreshToken: String) async throws -> GitHubOAuthCredentials {
        try validateConfiguration()
        let response: TokenResponse = try await post(url: URL(string: "https://github.com/login/oauth/access_token")!, parameters: [
            "client_id": clientID, "grant_type": "refresh_token", "refresh_token": refreshToken
        ])
        if response.error == "bad_refresh_token" {
            throw GitHubOAuthError.refreshTokenInvalid
        }
        guard response.error == nil, response.accessToken != nil else {
            throw GitHubOAuthError.server(response.errorDescription ?? "GitHub could not refresh the session.")
        }
        return GitHubOAuthCredentials(response: response, now: .now)
    }

    private func validateConfiguration() throws {
        guard !clientID.isEmpty, clientID != "SET_YOUR_GITHUB_OAUTH_CLIENT_ID" else { throw GitHubOAuthError.missingClientID }
    }

    private func post<Response: Decodable>(url: URL, parameters: [String: String]) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = parameters.map { "\($0.key.urlFormEncoded)=\($0.value.urlFormEncoded)" }.sorted().joined(separator: "&").data(using: .utf8)
        let (data, response) = try await performWithRetry(request)
        guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else { throw GitHubOAuthError.invalidResponse }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func performWithRetry(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var attempt = 0

        while true {
            do {
                return try await transport.data(for: request)
            } catch {
                attempt += 1
                guard attempt < 3, error.isTransientNetworkFailure else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }
}

private extension Error {
    var isTransientNetworkFailure: Bool {
        guard let urlError = self as? URLError else { return false }
        return [
            .networkConnectionLost,
            .notConnectedToInternet,
            .cannotConnectToHost,
            .cannotFindHost,
            .dnsLookupFailed,
            .timedOut
        ].contains(urlError.code)
    }
}

private struct DeviceCodeResponse: Decodable {
    let deviceCode: String?; let userCode: String?; let verificationURI: String?; let expiresIn: Int?; let interval: Int?; let error: String?; let errorDescription: String?
    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"; case userCode = "user_code"; case verificationURI = "verification_uri"
        case expiresIn = "expires_in"; case interval; case error; case errorDescription = "error_description"
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String?; let expiresIn: Int?; let refreshToken: String?; let refreshTokenExpiresIn: Int?; let error: String?; let errorDescription: String?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"; case expiresIn = "expires_in"; case refreshToken = "refresh_token"
        case refreshTokenExpiresIn = "refresh_token_expires_in"; case error; case errorDescription = "error_description"
    }
}

private extension String {
    var urlFormEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
