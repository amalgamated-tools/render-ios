import Foundation
import Observation
import RenderAPI

/// A build source: one repo or image that Render builds once and several services deploy from.
struct BuildSource: Identifiable, Hashable, Sendable {
    /// Where the source's code comes from. Render sends exactly one of `git` and `image`.
    enum Origin: Hashable, Sendable {
        case git(Git)
        case image(url: String)
        /// Neither was sent. Not seen live; shown as "Unknown source" rather than failing the list.
        case unknown
    }

    struct Git: Hashable, Sendable {
        let repo: String
        let branch: String?
        let rootDir: String?
        /// Free text, as Render sent it (`Scripts/build-source-quirks.py`).
        let runtime: String
        let region: String?
        let buildCommand: String?
        let dockerfilePath: String?
        let dockerContext: String?
        /// Glob patterns a commit must touch to start a build. Empty means any change does.
        let watchedPaths: [String]
        /// Glob patterns that never start a build.
        let ignoredPaths: [String]

        var runtimeTitle: String { BuildSource.title(runtime) }
        var regionTitle: String? { region.map { $0.replacingOccurrences(of: "_", with: " ").capitalized } }
        /// The repo without its scheme, which is all a phone-width row has room for.
        var repoDisplay: String {
            repo.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        }
    }

    struct LinkedService: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
    }

    let id: String
    let name: String
    let projectID: String?
    let origin: Origin
    /// Sorted by name.
    let services: [LinkedService]
    let createdAt: Date
    let updatedAt: Date

    /// One line for the list row: the repo and branch, or the image.
    var originSummary: String {
        switch origin {
        case .git(let git): [git.repoDisplay, git.branch].compactMap(\.self).joined(separator: " · ")
        case .image(let url): url
        case .unknown: "Unknown source"
        }
    }

    static func title(_ runtime: String) -> String {
        switch runtime {
        case "node": "Node"
        case "go": "Go"
        default: runtime.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty ? nil : $0 }
    }

    init(_ payload: Operations.ListBuildSources.Output.Ok.Body.JsonPayloadPayload.BuildSourcePayload) {
        id = payload.id
        name = payload.name
        projectID = Self.nonEmpty(payload.projectId)
        if let git = payload.git {
            origin = .git(Git(
                repo: git.repoUrl ?? "",
                branch: Self.nonEmpty(git.branch),
                rootDir: Self.nonEmpty(git.rootDir),
                runtime: git.runtime,
                region: Self.nonEmpty(git.region),
                buildCommand: Self.nonEmpty(git.buildCommand),
                dockerfilePath: Self.nonEmpty(git.dockerfilePath),
                dockerContext: Self.nonEmpty(git.dockerContext),
                watchedPaths: git.buildFilter?.paths ?? [],
                ignoredPaths: git.buildFilter?.ignoredPaths ?? []
            ))
        } else if let image = payload.image {
            origin = .image(url: image.imageUrl)
        } else {
            origin = .unknown
        }
        services = payload.serviceLinks
            .map { LinkedService(id: $0.id, name: $0.name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        createdAt = payload.createdAt
        updatedAt = payload.updatedAt
    }
}

/// The workspace's build sources, read-only.
///
/// Read-only because the writes can't be checked: creating, editing or deleting a build source, and
/// starting a build, need the `buildsources.read_write` scope, which the dashboard can't grant yet.
/// Its env vars and secret files need `buildsources.secrets.read`, which it can't grant either, so they
/// aren't shown. See #50.
///
/// What the live API showed, which shaped this:
/// - `GET /build-sources` answers `[]` for the test workspace, so a populated response hasn't been
///   seen live. Runtime, region and build status are free text (`Scripts/build-source-quirks.py`), so
///   a value Render adds later doesn't break the list.
/// - The list items carry every field `GET /build-sources/{id}` does, so there is no detail read.
@MainActor
@Observable
final class BuildSourcesStore {
    /// Sorted by name.
    private(set) var sources: [BuildSource] = []
    /// Where the list stopped, when Render has more than the app reads.
    private(set) var truncatedAt: Int?
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?

    private let client: RenderClient
    let ownerID: String
    private let pageSize: Int
    private let limit: Int
    private var generation = 0

    init(client: RenderClient, ownerID: String, pageSize: Int = 100, limit: Int = 1000) {
        self.client = client
        self.ownerID = ownerID
        self.pageSize = pageSize
        self.limit = limit
    }

    func source(id: String) -> BuildSource? { sources.first { $0.id == id } }

    func load() async {
        generation += 1
        let current = generation
        let client = client
        let ownerID = ownerID
        do {
            let collected = try await CursorPaginator(pageSize: pageSize) { cursor, limit in
                try await client.api
                    .listBuildSources(query: .init(ownerId: [ownerID], cursor: cursor, limit: limit))
                    .ok.body.json
            } unwrap: { envelope in
                (BuildSource(envelope.buildSource), envelope.cursor)
            }
            .collect(limit: limit)
            guard current == generation else { return }
            sources = collected.elements
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            truncatedAt = collected.truncatedAt
            errorMessage = nil
        } catch {
            // A cancelled request isn't a failure: keep what's on screen and say nothing.
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        hasLoaded = true
    }
}
