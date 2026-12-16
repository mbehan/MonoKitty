import Foundation

public protocol GitHubTransport: Sendable {
    /// Sends a URL request and returns its response body and metadata.
    /// - Parameter request: The fully configured request to send.
    /// - Returns: The response data and URL response.
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

public struct URLSessionTransport: GitHubTransport {
    private let session: URLSession

    /// Creates a transport backed by a URL session.
    /// - Parameter session: The session used to send requests.
    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Sends a request using the configured URL session.
    /// - Parameter request: The request to send.
    /// - Returns: The response data and URL response.
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}
