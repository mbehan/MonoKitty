import Foundation

public struct GitHubUser: Decodable, Sendable {
    public let login: String
}

public struct GitHubRateLimitOverview: Decodable, Sendable {
    public let resources: [String: GitHubRateLimit]
    public let rate: GitHubRateLimit?
}

public struct GitHubRateLimit: Decodable, Sendable {
    public let limit: Int
    public let used: Int
    public let remaining: Int
    public let reset: Int

    public var resetAt: Date {
        Date(timeIntervalSince1970: TimeInterval(reset))
    }
}

public struct GitHubRepository: Decodable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let fullName: String
    public let description: String?
    public let isPrivate: Bool
    public let owner: Owner

    public struct Owner: Decodable, Sendable {
        public let login: String

        /// Creates a repository owner value for previews, tests, or locally constructed models.
        /// - Parameter login: The owner's GitHub login.
        public init(login: String) {
            self.login = login
        }
    }

    /// Creates a repository value for previews, tests, or locally constructed models.
    public init(id: Int, name: String, fullName: String, description: String?, isPrivate: Bool, owner: Owner) {
        self.id = id
        self.name = name
        self.fullName = fullName
        self.description = description
        self.isPrivate = isPrivate
        self.owner = owner
    }

    enum CodingKeys: String, CodingKey {
        case id, name, description, owner
        case fullName = "full_name"
        case isPrivate = "private"
    }
}

public struct RepositoryFilePayload: Sendable {
    public let path: String
    public let content: Data

    /// Creates a file payload for a multi-file commit.
    ///
    /// - Parameters:
    ///   - path: The destination path in the repository.
    ///   - content: The unencoded file data.
    public init(path: String, content: Data) {
        self.path = path
        self.content = content
    }
}

public struct GitHubPagesSite: Decodable, Sendable {
    public let htmlURL: URL?

    enum CodingKeys: String, CodingKey {
        case htmlURL = "html_url"
    }
}

public struct GitHubPagesBuild: Decodable, Sendable {
    public let status: String
    public let createdAt: Date
    public let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case status
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

public struct GitHubContentItem: Decodable, Identifiable, Sendable {
    public let path: String
    public let name: String
    public let type: ItemType
    public var id: String { path }

    /// Creates a content item for previews, tests, or locally constructed models.
    public init(path: String, name: String, type: ItemType) {
        self.path = path
        self.name = name
        self.type = type
    }

    public enum ItemType: String, Decodable, Sendable {
        case file, dir, symlink, submodule
    }
}

public struct GitHubCommit: Decodable, Identifiable, Sendable {
    public let sha: String
    public let htmlURL: URL?
    public let commit: Details
    public let author: GitHubUser?
    public var id: String { sha }

    public var headline: String {
        commit.message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? sha
    }

    public var summary: String? {
        let lines = commit.message.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else { return nil }
        let detail = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    public var shortSHA: String { String(sha.prefix(7)) }
    public var authorName: String { author?.login ?? commit.author.name }

    enum CodingKeys: String, CodingKey {
        case sha, commit, author
        case htmlURL = "html_url"
    }

    public struct Details: Decodable, Sendable {
        public let message: String
        public let author: Signature
    }

    public struct Signature: Decodable, Sendable {
        public let name: String
        public let date: Date
    }
}

public struct GitHubAPIError: LocalizedError, Sendable {
    public let message: String
    public let statusCode: Int?
    public var errorDescription: String? { message }

    /// Creates an API error with a user-readable GitHub failure message.
    /// - Parameter message: The message describing the failed request.
    public init(message: String, statusCode: Int? = nil) {
        self.message = message
        self.statusCode = statusCode
    }
}
