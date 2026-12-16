import Foundation

public enum GitHubCommitProgress: Sendable, Equatable {
    case preparing
    case uploadingFile(completed: Int, total: Int, path: String)
    case finalizing
    case complete
}

public struct GitHubClient: Sendable {
    private let tokenProvider: @Sendable () async throws -> String
    private let unauthorizedHandler: @Sendable (String) async -> Void
    private let transport: any GitHubTransport
    private let baseURL: URL

    /// Creates a client that obtains a fresh access token before each request.
    ///
    /// Use this initializer when your app manages expiring credentials. The optional
    /// unauthorized handler runs after GitHub returns HTTP 401.
    ///
    /// - Parameters:
    ///   - tokenProvider: An asynchronous closure that returns a valid OAuth access token.
    ///   - unauthorizedHandler: A closure used to invalidate or clear rejected credentials.
    ///   - transport: The HTTP transport, typically ``URLSessionTransport``.
    ///   - baseURL: The GitHub API base URL. Override this for testing or GitHub Enterprise.
    public init(
        tokenProvider: @escaping @Sendable () async throws -> String,
        unauthorizedHandler: @escaping @Sendable (String) async -> Void = { _ in },
        transport: any GitHubTransport = URLSessionTransport(),
        baseURL: URL = URL(string: "https://api.github.com")!
    ) {
        self.tokenProvider = tokenProvider
        self.unauthorizedHandler = unauthorizedHandler
        self.transport = transport
        self.baseURL = baseURL
    }

    /// Creates a client that uses one fixed access token for every request.
    ///
    /// This is convenient for short-lived clients and previews. Use
    /// ``init(tokenProvider:unauthorizedHandler:transport:baseURL:)`` when tokens can expire.
    ///
    /// - Parameters:
    ///   - token: A GitHub OAuth access token.
    ///   - transport: The HTTP transport to use.
    public init(token: String, transport: any GitHubTransport = URLSessionTransport()) {
        self.init(tokenProvider: { token }, transport: transport)
    }

    /// Fetches the GitHub user associated with the current access token.
    /// - Returns: The authenticated user's profile summary.
    public func fetchAuthenticatedUser() async throws -> GitHubUser {
        try await sendRequest(path: "/user")
    }

    /// Fetches all primary rate-limit resource buckets for the authenticated user.
    public func fetchRateLimits() async throws -> GitHubRateLimitOverview {
        try await sendRequest(path: "/rate_limit")
    }

    /// Fetches a saved repository directly, without relying on the repository list's page limit.
    public func fetchRepository(owner: String, repository: String) async throws -> GitHubRepository {
        try await sendRequest(path: "/repos/\(owner)/\(repository)")
    }

    /// Fetches repositories accessible to the authenticated user.
    /// - Returns: Up to 100 repositories sorted by full name.
    public func fetchRepositories() async throws -> [GitHubRepository] {
        try await sendRequest(path: "/user/repos", queryItems: [
            URLQueryItem(name: "per_page", value: "100"),
            URLQueryItem(name: "sort", value: "full_name")
        ])
    }

    /// Creates an independent repository from a GitHub template repository.
    public func createRepositoryFromTemplate(
        templateOwner: String,
        templateRepository: String,
        owner: String,
        name: String,
        isPrivate: Bool
    ) async throws -> GitHubRepository {
        try await sendRequest(
            path: "/repos/\(templateOwner)/\(templateRepository)/generate",
            method: "POST",
            body: CreateRepositoryFromTemplateRequest(
                owner: owner,
                name: name,
                isPrivate: isPrivate,
                includeAllBranches: false
            )
        )
    }

    /// Configures GitHub Pages for a branch-based or workflow-based deployment.
    @discardableResult
    public func createPagesSite(
        owner: String,
        repository: String,
        buildType: GitHubPagesBuildType,
        branch: String? = nil,
        path: String = "/"
    ) async throws -> GitHubPagesSite {
        let source = branch.map { CreatePagesRequest.Source(branch: $0, path: path) }
        return try await sendRequest(
            path: "/repos/\(owner)/\(repository)/pages",
            method: "POST",
            body: CreatePagesRequest(buildType: buildType.rawValue, source: source)
        )
    }

    /// Fetches the current GitHub Pages configuration for a repository.
    public func fetchPagesSite(owner: String, repository: String) async throws -> GitHubPagesSite {
        try await sendRequest(path: "/repos/\(owner)/\(repository)/pages")
    }

    /// Fetches the most recent build for a GitHub Pages site.
    public func fetchLatestPagesBuild(owner: String, repository: String) async throws -> GitHubPagesBuild {
        try await sendRequest(path: "/repos/\(owner)/\(repository)/pages/builds/latest")
    }

    /// Fetches the files and directories at a path in a repository.
    ///
    /// - Parameters:
    ///   - owner: The repository owner's login or organization name.
    ///   - repository: The repository name.
    ///   - path: A repository-relative directory path, or an empty string for the root.
    ///   - ref: An optional branch, tag, or commit SHA used to pin the directory listing.
    /// - Returns: The contents returned by GitHub for the requested directory.
    public func fetchRepositoryContents(
        owner: String,
        repository: String,
        path: String = "",
        ref: String? = nil
    ) async throws -> [GitHubContentItem] {
        let suffix = path.isEmpty ? "" : "/\(path)"
        let queryItems = ref.map { [URLQueryItem(name: "ref", value: $0)] } ?? []
        return try await sendRequest(
            path: "/repos/\(owner)/\(repository)/contents\(suffix)",
            queryItems: queryItems
        )
    }

    /// Fetches the unencoded contents of one file in a repository.
    public func fetchRepositoryFile(owner: String, repository: String, path: String, ref: String? = nil) async throws -> Data {
        let suffix = path.isEmpty ? "" : "/\(path)"
        let requestPath = "/repos/\(owner)/\(repository)/contents\(suffix)"
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw GitHubAPIError(message: "Invalid GitHub API URL.")
        }
        components.percentEncodedPath = requestPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? requestPath
        if let ref { components.queryItems = [URLQueryItem(name: "ref", value: ref)] }
        guard let url = components.url else {
            throw GitHubAPIError(message: "Invalid GitHub API URL.")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let accessToken = try await tokenProvider()
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let (data, response) = try await performWithRetry(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubAPIError(message: "GitHub API returned an invalid response.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 { await unauthorizedHandler(accessToken) }
            let responseError = try? makeDecoder().decode(GitHubAPIResponseError.self, from: data)
            throw GitHubAPIError(
                message: responseError?.displayMessage ?? "GitHub API request failed with status code \(httpResponse.statusCode).",
                statusCode: httpResponse.statusCode
            )
        }
        return data
    }

    /// Fetches commits for a repository, optionally restricted to a file or directory.
    ///
    /// - Parameters:
    ///   - owner: The repository owner's login or organization name.
    ///   - repository: The repository name.
    ///   - path: An optional repository-relative path used to filter commits.
    ///   - perPage: The maximum number of commits to request.
    /// - Returns: Commits in the order supplied by GitHub.
    public func fetchCommitHistory(owner: String, repository: String, path: String = "", perPage: Int = 30) async throws -> [GitHubCommit] {
        var queryItems = [URLQueryItem(name: "per_page", value: String(perPage))]
        if !path.isEmpty { queryItems.append(URLQueryItem(name: "path", value: path)) }
        return try await sendRequest(path: "/repos/\(owner)/\(repository)/commits", queryItems: queryItems)
    }

    /// Creates a single file and commit through GitHub's repository contents API.
    ///
    /// - Parameters:
    ///   - owner: The repository owner's login or organization name.
    ///   - repository: The repository name.
    ///   - path: The destination path, including the file name.
    ///   - message: The commit message.
    ///   - content: The unencoded file data; MonoKitty performs Base64 encoding.
    public func createFile(owner: String, repository: String, path: String, message: String, content: Data) async throws {
        let _: GitHubCreateFileResponse = try await sendRequest(
            path: "/repos/\(owner)/\(repository)/contents/\(path)",
            method: "PUT",
            body: CreateFileRequest(message: message, content: content.base64EncodedString())
        )
    }

    /// Returns the default branch revision for consistent file reads and guarded saves.
    public func fetchRepositoryHeadSHA(owner: String, repository: String) async throws -> String {
        let details: GitHubRepositoryDetails = try await sendRequest(path: "/repos/\(owner)/\(repository)")
        let reference: GitHubReference = try await sendRequest(
            path: "/repos/\(owner)/\(repository)/git/ref/heads/\(details.defaultBranch)"
        )
        return reference.object.sha
    }

    /// Creates one commit containing multiple files on the repository's default branch.
    ///
    /// MonoKitty creates blobs and a tree, creates the commit, then advances the branch
    /// reference. Pass at least one file.
    ///
    /// - Parameters:
    ///   - owner: The repository owner's login or organization name.
    ///   - repository: The repository name.
    ///   - message: The commit message.
    ///   - files: The destination paths and unencoded contents to commit together.
    ///   - expectedHeadSHA: If supplied, reject a save based on an outdated repository snapshot.
    public func createCommit(
        owner: String,
        repository: String,
        message: String,
        files: [RepositoryFilePayload],
        expectedHeadSHA: String? = nil,
        progress: (@Sendable (GitHubCommitProgress) async -> Void)? = nil
    ) async throws {
        guard !files.isEmpty else { throw GitHubAPIError(message: "At least one file is required to create a commit.") }
        guard let oversizedFile = files.first(where: { $0.content.count >= 100_000_000 }) else {
            await progress?(.preparing)
            return try await createValidatedCommit(owner: owner, repository: repository, message: message, files: files, expectedHeadSHA: expectedHeadSHA, progress: progress)
        }
        throw GitHubAPIError(message: "\(oversizedFile.path) is too large for GitHub. Each committed file must be smaller than 100 MB.")
    }

    private func createValidatedCommit(
        owner: String,
        repository: String,
        message: String,
        files: [RepositoryFilePayload],
        expectedHeadSHA: String?,
        progress: (@Sendable (GitHubCommitProgress) async -> Void)?
    ) async throws {
        let details: GitHubRepositoryDetails = try await sendRequest(path: "/repos/\(owner)/\(repository)")
        let branch = details.defaultBranch
        let reference: GitHubReference = try await sendRequest(path: "/repos/\(owner)/\(repository)/git/ref/heads/\(branch)")
        if let expectedHeadSHA, reference.object.sha != expectedHeadSHA {
            throw GitHubAPIError(message: "The repository changed while preparing this save. Your edits have been kept; try saving again.")
        }
        let parent: GitHubGitCommit = try await sendRequest(path: "/repos/\(owner)/\(repository)/git/commits/\(reference.object.sha)")
        var entries: [CreateTreeRequest.Entry] = []
        for (index, file) in files.enumerated() {
            await progress?(.uploadingFile(completed: index, total: files.count, path: file.path))
            if let content = String(data: file.content, encoding: .utf8), !content.contains("\0") {
                entries.append(.init(
                    path: file.path,
                    mode: "100644",
                    type: "blob",
                    sha: nil,
                    content: content
                ))
            } else {
                let blob: GitHubBlob = try await sendRequest(
                    path: "/repos/\(owner)/\(repository)/git/blobs",
                    method: "POST",
                    body: CreateBlobRequest(content: file.content.base64EncodedString(), encoding: "base64")
                )
                entries.append(.init(
                    path: file.path,
                    mode: "100644",
                    type: "blob",
                    sha: blob.sha,
                    content: nil
                ))
            }
        }
        await progress?(.finalizing)
        let tree: GitHubTree = try await sendRequest(
            path: "/repos/\(owner)/\(repository)/git/trees",
            method: "POST",
            body: CreateTreeRequest(baseTree: parent.tree.sha, tree: entries)
        )
        let commit: GitHubCreatedCommit = try await sendRequest(
            path: "/repos/\(owner)/\(repository)/git/commits",
            method: "POST",
            body: CreateCommitRequest(message: message, tree: tree.sha, parents: [reference.object.sha])
        )
        let _: GitHubReference = try await sendRequest(
            path: "/repos/\(owner)/\(repository)/git/refs/heads/\(branch)",
            method: "PATCH",
            body: UpdateReferenceRequest(sha: commit.sha, force: false)
        )
        await progress?(.complete)
    }

    private func sendRequest<Response: Decodable>(path: String) async throws -> Response {
        try await sendRequest(path: path, queryItems: [], method: "GET", body: Optional<EmptyRequest>.none)
    }

    private func sendRequest<Response: Decodable>(path: String, queryItems: [URLQueryItem]) async throws -> Response {
        try await sendRequest(path: path, queryItems: queryItems, method: "GET", body: Optional<EmptyRequest>.none)
    }

    private func sendRequest<RequestBody: Encodable, Response: Decodable>(path: String, queryItems: [URLQueryItem] = [], method: String, body: RequestBody?) async throws -> Response {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw GitHubAPIError(message: "Invalid GitHub API URL.")
        }
        components.percentEncodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else { throw GitHubAPIError(message: "Invalid GitHub API URL.") }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 300
        request.httpMethod = method
        let accessToken = try await tokenProvider()
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await performWithRetry(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubAPIError(message: "GitHub API returned an invalid response.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 { await unauthorizedHandler(accessToken) }
            let responseError = try? makeDecoder().decode(GitHubAPIResponseError.self, from: data)
            throw GitHubAPIError(
                message: responseError?.displayMessage ?? "GitHub API request failed with status code \(httpResponse.statusCode).",
                statusCode: httpResponse.statusCode
            )
        }
        do { return try makeDecoder().decode(Response.self, from: data) }
        catch { throw GitHubAPIError(message: "Failed to decode GitHub API response: \(error.localizedDescription)") }
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func performWithRetry(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let maximumAttempts = 3
        for attempt in 1...maximumAttempts {
            do {
                if request.isGitHubMutation {
                    try await GitHubMutationThrottle.shared.waitForTurn()
                }
                let result = try await transport.data(for: request)
                if let response = result.1 as? HTTPURLResponse, attempt < maximumAttempts {
                    if let delay = rateLimitRetryDelay(response: response, data: result.0) {
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                    if request.isSafeToRetry, (500...599).contains(response.statusCode) {
                        try await Task.sleep(for: .seconds(attempt))
                        continue
                    }
                }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard request.isSafeToRetry, attempt < maximumAttempts else { throw error }
                try await Task.sleep(for: .seconds(attempt))
            }
        }
        throw GitHubAPIError(message: "GitHub API request failed after multiple attempts.")
    }

    private func rateLimitRetryDelay(
        response: HTTPURLResponse,
        data: Data
    ) -> TimeInterval? {
        // A primary quota reset can be close to an hour away. Return that response
        // immediately instead of leaving an app operation suspended until reset.
        guard response.value(forHTTPHeaderField: "X-RateLimit-Remaining") != "0" else {
            return nil
        }

        let message = (try? makeDecoder().decode(GitHubAPIResponseError.self, from: data).message)
            ?? ""
        let isRateLimited = response.statusCode == 429
            || (response.statusCode == 403
                && (message.localizedCaseInsensitiveContains("secondary rate limit")
                    || message.localizedCaseInsensitiveContains("abuse detection")))
        guard isRateLimited,
              let retryAfter = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(retryAfter),
              seconds <= 10 else {
            return nil
        }
        return max(seconds, 1)
    }
}

private struct GitHubAPIResponseError: Decodable {
    let message: String
    let errors: [Detail]?

    var displayMessage: String {
        let details = errors?.compactMap(\.displayMessage) ?? []
        guard !details.isEmpty else { return message }
        return details.formatted()
    }

    struct Detail: Decodable {
        let message: String?
        let resource: String?
        let field: String?
        let code: String?

        var displayMessage: String? {
            if let message, !message.isEmpty {
                return message
            }
            guard let field, let code, !field.isEmpty, !code.isEmpty else {
                return nil
            }
            return "\(field) \(code.replacingOccurrences(of: "_", with: " "))"
        }

        init(from decoder: any Decoder) throws {
            if let value = try? decoder.singleValueContainer().decode(String.self) {
                message = value
                resource = nil
                field = nil
                code = nil
                return
            }

            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            resource = try container.decodeIfPresent(String.self, forKey: .resource)
            field = try container.decodeIfPresent(String.self, forKey: .field)
            code = try container.decodeIfPresent(String.self, forKey: .code)
        }

        private enum CodingKeys: String, CodingKey {
            case message, resource, field, code
        }
    }
}
public enum GitHubPagesBuildType: String, Sendable { case legacy, workflow }
private struct CreateRepositoryFromTemplateRequest: Encodable {
    let owner: String
    let name: String
    let isPrivate: Bool
    let includeAllBranches: Bool

    enum CodingKeys: String, CodingKey {
        case owner, name
        case isPrivate = "private"
        case includeAllBranches = "include_all_branches"
    }
}
private struct CreatePagesRequest: Encodable {
    let buildType: String
    let source: Source?
    enum CodingKeys: String, CodingKey { case buildType = "build_type"; case source }
    struct Source: Encodable { let branch: String; let path: String }
}
private struct CreateFileRequest: Encodable { let message: String; let content: String }
private struct GitHubCreateFileResponse: Decodable { let content: GitHubCreatedContent }
private struct GitHubCreatedContent: Decodable { let path: String }
private struct GitHubRepositoryDetails: Decodable { let defaultBranch: String; enum CodingKeys: String, CodingKey { case defaultBranch = "default_branch" } }
private struct GitHubReference: Decodable { let object: ReferenceObject; struct ReferenceObject: Decodable { let sha: String } }
private struct GitHubGitCommit: Decodable { let tree: TreeObject; struct TreeObject: Decodable { let sha: String } }
private struct GitHubBlob: Decodable { let sha: String }
private struct GitHubTree: Decodable { let sha: String }
private struct GitHubCreatedCommit: Decodable { let sha: String }
private struct CreateBlobRequest: Encodable { let content: String; let encoding: String }
private struct CreateTreeRequest: Encodable {
    let baseTree: String; let tree: [Entry]
    enum CodingKeys: String, CodingKey { case baseTree = "base_tree"; case tree }
    struct Entry: Encodable {
        let path: String
        let mode: String
        let type: String
        let sha: String?
        let content: String?
    }
}
private struct CreateCommitRequest: Encodable { let message: String; let tree: String; let parents: [String] }
private struct UpdateReferenceRequest: Encodable { let sha: String; let force: Bool }
private struct EmptyRequest: Encodable {}

private actor GitHubMutationThrottle {
    static let shared = GitHubMutationThrottle()
    private var lastRequestDate: Date?

    func waitForTurn() async throws {
        if let lastRequestDate {
            let elapsed = Date().timeIntervalSince(lastRequestDate)
            if elapsed < 1 {
                try await Task.sleep(for: .seconds(1 - elapsed))
            }
        }
        lastRequestDate = Date()
    }
}

private extension URLRequest {
    var isGitHubMutation: Bool {
        guard let httpMethod else { return false }
        return ["POST", "PUT", "PATCH", "DELETE"].contains(httpMethod)
    }

    var isSafeToRetry: Bool {
        guard let httpMethod else { return true }
        return ["GET", "HEAD", "OPTIONS"].contains(httpMethod)
    }
}
