import Foundation
import RenderAPI

/// A saved login Render uses to pull images from a private registry. Render never returns the token.
struct RegistryCredential: Identifiable, Hashable, Sendable {
    enum Registry: Hashable, Sendable {
        case github, gitlab, docker, googleArtifact, awsECR
        /// A registry the app doesn't know yet; the raw value is shown as-is.
        case other(String)

        init(raw: String) {
            switch raw {
            case "GITHUB": self = .github
            case "GITLAB": self = .gitlab
            case "DOCKER": self = .docker
            case "GOOGLE_ARTIFACT": self = .googleArtifact
            case "AWS_ECR": self = .awsECR
            default: self = .other(raw)
            }
        }

        var title: String {
            switch self {
            case .github: "GitHub"
            case .gitlab: "GitLab"
            case .docker: "Docker Hub"
            case .googleArtifact: "Google Artifact Registry"
            case .awsECR: "Amazon ECR"
            case .other(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    let id: String
    let name: String
    let registry: Registry
    let username: String
    let updatedAt: Date
}

/// The workspace's registry credentials, read-only.
///
/// What the live API showed, which shaped this:
/// - `GET /registrycredentials` returns a plain array with no cursor, and passing an item's ID as
///   `cursor` is a `400`, so there is no way past the first page. `limit` is at most 100 (101 is a
///   `400`), so one request asks for 100. If all 100 come back the list may be cut off, and the
///   screen says so; a workspace with exactly 100 gets that note too, since the API can't tell
///   the two apart.
/// - The list items carry every field `GET /registrycredentials/{id}` does, so there is no detail read.
/// - `registry` is free text in responses (`Scripts/registry-ip-quirks.py`), so a registry Render
///   adds later doesn't break the whole list.
@MainActor
@Observable
final class RegistryCredentialsStore {
    /// The most one request returns, and so the most the app can show.
    static let limit = 100

    /// Sorted by name.
    private(set) var credentials: [RegistryCredential] = []
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    /// Whether the last successful load filled a whole page, so Render may hold more.
    private(set) var mayHaveMore = false

    private let client: RenderClient
    let ownerID: String
    private var generation = 0

    init(client: RenderClient, ownerID: String) {
        self.client = client
        self.ownerID = ownerID
    }

    func load() async {
        generation += 1
        let current = generation
        let client = client
        let ownerID = ownerID
        do {
            let listed = try await client.api
                .listRegistryCredentials(query: .init(ownerId: [ownerID], limit: Self.limit))
                .ok.body.json
            guard current == generation else { return }
            credentials = listed
                .map {
                    RegistryCredential(
                        id: $0.id,
                        name: $0.name,
                        registry: .init(raw: $0.registry),
                        username: $0.username,
                        updatedAt: $0.updatedAt
                    )
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            mayHaveMore = listed.count >= Self.limit
            errorMessage = nil
        } catch {
            // A cancelled request isn't a failure: keep what's on screen and say nothing.
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        hasLoaded = true
    }
}
