# MonoKitty

A small Swift package for a focused subset of the GitHub REST API, device-flow authentication, and Keychain credential storage. MonoKitty supports apps that read repository files and publish changes as Git commits. It has no third-party dependencies and is not a complete GitHub SDK.

## Features

- GitHub device authorization and refresh-token exchange.
- Keychain-backed credential storage, plus a storage protocol for custom implementations.
- Authenticated user profiles, repository discovery, and rate-limit information.
- Repository directory listings, raw file reads, commit history, and revision queries.
- Single-file writes and multi-file commits on the default branch, with optional expected-revision checks and progress callbacks.
- Creating repositories from GitHub templates and configuring or inspecting GitHub Pages.
- Async/await APIs, `Sendable` models, injectable HTTP transport, and tests using stub responses.

## Requirements

- Swift 6.2 or later, with an Xcode version supporting that Swift tools version.
- iOS 17 or later, or macOS 14 or later. Keychain storage uses Apple's Security framework.
- A GitHub OAuth registration with **Device Flow** enabled for interactive sign-in, and permissions appropriate to the operations your app performs.

## Add to an iOS project in Xcode

1. Open your app project and choose **File → Add Package Dependencies…**.
2. Enter `https://github.com/mbehan/MonoKitty.git` in the package URL field.
3. Select **Up to Next Minor Version**, starting at **0.1.0**, then choose **Add Package**. Use **Exact Version: 0.1.0** to keep this release fixed.
4. Add the **MonoKitty** library product to your app target.
5. Add `import MonoKitty` to the Swift files that use it.

For another Swift package, add the dependency and product to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/mbehan/MonoKitty.git", .upToNextMinor(from: "0.1.0"))
],
targets: [
    .target(name: "YourTarget", dependencies: [
        .product(name: "MonoKitty", package: "MonoKitty")
    ])
]
```

## Device sign-in

Create an OAuth registration for your own app and enable Device Flow in its GitHub settings. The client ID is public; no client secret belongs in an iOS app or this package.

```swift
import MonoKitty

let oauth = GitHubOAuthClient(clientID: "YOUR_PUBLIC_OAUTH_CLIENT_ID")
let authorization = try await oauth.requestDeviceAuthorization()

// Show authorization.userCode and open authorization.verificationURL
// so the person can approve sign-in before polling completes.
let credentials = try await oauth.pollForCredentials(authorization)

let store = KeychainCredentialStore(service: "com.example.YourApp")
try store.save(credentials)

let client = GitHubClient(tokenProvider: {
    guard let saved = try store.load() else {
        throw GitHubOAuthError.notAuthenticated
    }
    return saved.accessToken
})

let user = try await client.fetchAuthenticatedUser()
let repositories = try await client.fetchRepositories()
```

The host app owns sign-in UI, account selection, and credential lifecycle. Check `credentials.shouldRefresh` and, when a refresh token is available, call `oauth.refreshCredentials(using:)` and save the replacement credentials before using them. Coordinate concurrent refreshes in your app. The client does not automatically refresh tokens. Its optional `unauthorizedHandler` receives the rejected token after HTTP 401 so your app can invalidate the matching session.

`fetchRepositories()` currently returns at most 100 repositories. Device-flow permissions and repository access depend on your GitHub registration and the signed-in account; MonoKitty does not grant access itself.

## Read and publish repository files

Given an authenticated `client`, read one revision and use it to guard a multi-file save:

```swift
import Foundation
import MonoKitty

let revision = try await client.fetchRepositoryHeadSHA(
    owner: "your-account", repository: "your-repository"
)
let data = try await client.fetchRepositoryFile(
    owner: "your-account", repository: "your-repository",
    path: "notes.txt", ref: revision
)

try await client.createCommit(
    owner: "your-account", repository: "your-repository",
    message: "Update notes",
    files: [RepositoryFilePayload(path: "notes.txt", content: Data("Updated notes\n".utf8))],
    expectedHeadSHA: revision
)
```

Commits target the repository's default branch. The client rejects an already-outdated expected revision and advances the branch without a force push; applications should handle conflicts and retry from a fresh snapshot. Each file must be smaller than 100 MB. Never hard-code access tokens, log credentials, or commit them to source control; persist them through a credential store.

## Development

Open `Package.swift` in Xcode, or run the Swift Testing suite on macOS:

```sh
swift test
```

Tests inject `GitHubTransport` stubs and use dummy credentials; they do not require a GitHub account or live credentials. `GitHubClient` also accepts an API base URL through its token-provider initializer for testing or compatible GitHub Enterprise endpoints. OAuth endpoints remain on GitHub.com.

## License

MIT. See [LICENSE](LICENSE).
