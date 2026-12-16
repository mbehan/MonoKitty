import Foundation
import Testing
@testable import MonoKitty

struct GitHubClientTests {
    @Test func authenticatedUserRequestUsesTokenAndDecodesResponse() async throws {
        let transport = StubTransport(statusCode: 200, body: #"{"login":"octocat"}"#)
        let client = GitHubClient(token: "secret", transport: transport)

        let user = try await client.fetchAuthenticatedUser()

        #expect(user.login == "octocat")
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/user")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func savedRepositoryIsFetchedDirectlyAndMetadataIsRefreshed() async throws {
        let transport = StubTransport(statusCode: 200, body: #"{"id":42,"name":"renamed","full_name":"team/renamed","description":null,"private":true,"owner":{"login":"team"}}"#)
        let client = GitHubClient(token: "secret", transport: transport)

        let repository = try await client.fetchRepository(owner: "octocat", repository: "old-name")

        #expect(repository.id == 42)
        #expect(repository.fullName == "team/renamed")
        #expect(repository.isPrivate)
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/repos/octocat/old-name")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func rateLimitsDecodeEveryResourceBucket() async throws {
        let body = #"{"resources":{"core":{"limit":5000,"used":12,"remaining":4988,"reset":1691591363},"future_bucket":{"limit":100,"used":2,"remaining":98,"reset":1691591091}},"rate":{"limit":5000,"used":12,"remaining":4988,"reset":1691591363}}"#
        let transport = StubTransport(statusCode: 200, body: body)
        let client = GitHubClient(token: "secret", transport: transport)

        let overview = try await client.fetchRateLimits()

        #expect(overview.resources.count == 2)
        #expect(overview.resources["core"]?.remaining == 4988)
        #expect(overview.resources["future_bucket"]?.used == 2)
        #expect(overview.rate?.limit == 5000)
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/rate_limit")
        #expect(request.httpMethod == "GET")
    }

    @Test func APIErrorIncludesGitHubMessage() async throws {
        let transport = StubTransport(statusCode: 403, body: #"{"message":"Forbidden"}"#)
        let client = GitHubClient(token: "secret", transport: transport)
        do {
            _ = try await client.fetchAuthenticatedUser()
            Issue.record("Expected the request to fail")
        } catch let error as GitHubAPIError {
            #expect(error.message == "Forbidden")
            #expect(error.statusCode == 403)
        } catch {
            Issue.record("Expected GitHubAPIError, received \(error)")
        }
        #expect(await transport.requestCount == 1)
    }

    @Test func unauthorizedHandlerReceivesRejectedAccessToken() async throws {
        let transport = StubTransport(statusCode: 401, body: #"{"message":"Bad credentials"}"#)
        let rejectedTokens = RejectedTokenRecorder()
        let client = GitHubClient(
            tokenProvider: { "superseded-token" },
            unauthorizedHandler: { token in
                await rejectedTokens.record(token)
            },
            transport: transport
        )

        do {
            _ = try await client.fetchAuthenticatedUser()
            Issue.record("Expected the request to fail")
        } catch let error as GitHubAPIError {
            #expect(error.statusCode == 401)
        }

        #expect(await rejectedTokens.tokens == ["superseded-token"])
    }

    @Test func APIErrorIncludesValidationDetails() async throws {
        let body = #"""
        {
          "message": "Validation Failed",
          "errors": [
            {
              "resource": "Repository",
              "field": "name",
              "code": "custom",
              "message": "Repository name is unavailable."
            }
          ]
        }
        """#
        let transport = StubTransport(statusCode: 422, body: body)
        let client = GitHubClient(token: "secret", transport: transport)

        do {
            _ = try await client.createRepositoryFromTemplate(
                templateOwner: "mbehan",
                templateRepository: "novanet-template",
                owner: "octocat",
                name: "existing-name",
                isPrivate: true
            )
            Issue.record("Expected the request to fail")
        } catch let error as GitHubAPIError {
            #expect(error.message == "Repository name is unavailable.")
            #expect(error.statusCode == 422)
        } catch {
            Issue.record("Expected GitHubAPIError, received \(error)")
        }
    }

    @Test func repositoryFileRequestsRawContent() async throws {
        let transport = StubTransport(statusCode: 200, body: "image bytes")
        let client = GitHubClient(token: "secret", transport: transport)

        let data = try await client.fetchRepositoryFile(
            owner: "octocat",
            repository: "site",
            path: "site/assets/posts/photo.jpg"
        )

        #expect(String(decoding: data, as: UTF8.self) == "image bytes")
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/repos/octocat/site/contents/site/assets/posts/photo.jpg")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw+json")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test func repositoryFileCanReadASpecificRevision() async throws {
        let transport = StubTransport(statusCode: 200, body: "{}")
        let client = GitHubClient(token: "secret", transport: transport)
        _ = try await client.fetchRepositoryFile(
            owner: "octocat", repository: "site", path: "config.json", ref: "revision-123"
        )
        let request = try #require(await transport.lastRequest)
        let components = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
        #expect(components.queryItems == [URLQueryItem(name: "ref", value: "revision-123")])
    }

    @Test func fetchHeadUsesTheDefaultBranch() async throws {
        let transport = CommitSnapshotTransport()
        let client = GitHubClient(token: "secret", transport: transport)
        #expect(try await client.fetchRepositoryHeadSHA(owner: "octocat", repository: "site") == "current-head")
        #expect(await transport.paths == ["/repos/octocat/site", "/repos/octocat/site/git/ref/heads/main"])
    }

    @Test func guardedCommitRejectsChangedHeadBeforeWritingAnything() async throws {
        let transport = CommitSnapshotTransport()
        let client = GitHubClient(token: "secret", transport: transport)
        do {
            try await client.createCommit(
                owner: "octocat", repository: "site", message: "Save config",
                files: [.init(path: "config.json", content: Data("{}".utf8))],
                expectedHeadSHA: "outdated-head"
            )
            Issue.record("Expected stale snapshot rejection")
        } catch let error as GitHubAPIError {
            #expect(error.message.contains("repository changed"))
        }
        #expect(await transport.methods == ["GET", "GET"])
    }

    @Test func guardedCommitUsesExpectedParentAndNeverForcePushes() async throws {
        let transport = CommitSnapshotTransport()
        let client = GitHubClient(token: "secret", transport: transport)
        try await client.createCommit(
            owner: "octocat", repository: "site", message: "Save config",
            files: [.init(path: "config.json", content: Data("{}".utf8))],
            expectedHeadSHA: "current-head"
        )
        let requests = await transport.requests
        let commit = try #require(requests.first { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/git/commits") == true })
        let body = try #require(JSONSerialization.jsonObject(with: commit.httpBody!) as? [String: Any])
        #expect(body["parents"] as? [String] == ["current-head"])
        let update = try #require(requests.last)
        #expect(update.httpMethod == "PATCH")
        let updateBody = try #require(JSONSerialization.jsonObject(with: update.httpBody!) as? [String: Any])
        #expect(updateBody["force"] as? Bool == false)
        #expect(updateBody["sha"] as? String == "new-commit")
    }

    @Test func createRepositoryFromTemplateUsesGenerateEndpointAndRequestedSettings() async throws {
        let body = #"{"id":42,"name":"my-site","full_name":"octocat/my-site","description":null,"private":true,"owner":{"login":"octocat"}}"#
        let transport = StubTransport(statusCode: 201, body: body)
        let client = GitHubClient(token: "secret", transport: transport)

        let repository = try await client.createRepositoryFromTemplate(
            templateOwner: "mbehan",
            templateRepository: "novanet-template",
            owner: "octocat",
            name: "my-site",
            isPrivate: true
        )

        #expect(repository.isPrivate)
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/repos/mbehan/novanet-template/generate")
        let payload = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(json["owner"] as? String == "octocat")
        #expect(json["name"] as? String == "my-site")
        #expect(json["private"] as? Bool == true)
        #expect(json["include_all_branches"] as? Bool == false)
    }

    @Test func createPagesSiteCanUseWorkflowPublishing() async throws {
        let transport = StubTransport(statusCode: 201, body: #"{"html_url":"https://octocat.github.io/my-site/"}"#)
        let client = GitHubClient(token: "secret", transport: transport)

        let site = try await client.createPagesSite(
            owner: "octocat",
            repository: "my-site",
            buildType: .workflow
        )

        #expect(site.htmlURL?.absoluteString == "https://octocat.github.io/my-site/")
        let request = try #require(await transport.lastRequest)
        #expect(request.url?.path == "/repos/octocat/my-site/pages")
        let payload = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(json["build_type"] as? String == "workflow")
        #expect(json["source"] == nil)
    }

    @Test func fetchPagesSiteUsesPagesEndpoint() async throws {
        let transport = StubTransport(statusCode: 200, body: #"{"html_url":"https://octocat.github.io/my-site/"}"#)
        let client = GitHubClient(token: "secret", transport: transport)

        let site = try await client.fetchPagesSite(owner: "octocat", repository: "my-site")

        #expect(site.htmlURL?.absoluteString == "https://octocat.github.io/my-site/")
        let request = try #require(await transport.lastRequest)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/repos/octocat/my-site/pages")
    }

    @Test func fetchLatestPagesBuildUsesLatestBuildEndpoint() async throws {
        let transport = StubTransport(
            statusCode: 200,
            body: #"{"status":"built","created_at":"2026-11-04T20:00:00Z","updated_at":"2026-11-04T20:01:00Z"}"#
        )
        let client = GitHubClient(token: "secret", transport: transport)

        let build = try await client.fetchLatestPagesBuild(owner: "octocat", repository: "my-site")

        #expect(build.status == "built")
        #expect(build.updatedAt > build.createdAt)
        let request = try #require(await transport.lastRequest)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/repos/octocat/my-site/pages/builds/latest")
    }
}

private actor CommitSnapshotTransport: GitHubTransport {
    private(set) var requests: [URLRequest] = []
    var paths: [String] { requests.compactMap { $0.url?.path } }
    var methods: [String] { requests.compactMap(\.httpMethod) }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        let body: String
        if path.hasSuffix("/git/ref/heads/main") || request.httpMethod == "PATCH" {
            body = #"{"ref":"refs/heads/main","object":{"sha":"current-head"}}"#
        } else if path.hasSuffix("/git/commits/current-head") {
            body = #"{"tree":{"sha":"base-tree"}}"#
        } else if path.hasSuffix("/git/trees") {
            body = #"{"sha":"new-tree"}"#
        } else if path.hasSuffix("/git/commits") {
            body = #"{"sha":"new-commit"}"#
        } else {
            body = #"{"default_branch":"main"}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

private actor RejectedTokenRecorder {
    private(set) var tokens: [String] = []

    func record(_ token: String) {
        tokens.append(token)
    }
}

private actor StubTransport: GitHubTransport {
    let statusCode: Int
    let body: String
    private(set) var lastRequest: URLRequest?
    private(set) var requestCount = 0

    init(statusCode: Int, body: String) {
        self.statusCode = statusCode
        self.body = body
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        lastRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}
