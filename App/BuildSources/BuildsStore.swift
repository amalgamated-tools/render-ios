import Foundation
import Observation
import RenderAPI

/// One build of a build source: a commit Render built, or an image version it pulled.
struct BuildSourceBuild: Identifiable, Hashable, Sendable {
    enum Status: Hashable, Sendable {
        case created, inProgress, succeeded, failed, canceled
        /// `unknown`, or a status the app doesn't know yet; the raw value is shown as-is.
        case other(String)

        init(raw: String) {
            switch raw {
            case "created": self = .created
            case "inProgress": self = .inProgress
            case "succeeded": self = .succeeded
            case "failed": self = .failed
            case "canceled": self = .canceled
            default: self = .other(raw)
            }
        }

        var title: String {
            switch self {
            case .created: "Queued"
            case .inProgress: "Building"
            case .succeeded: "Succeeded"
            case .failed: "Failed"
            case .canceled: "Canceled"
            case .other(let raw): raw.isEmpty ? "Unknown" : raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    let id: String
    /// Nil for an image build, which has no build run.
    let status: Status?
    let commitID: String?
    let commitURL: URL?
    /// The runtime Render built with, as the API spells it.
    let runtime: String?
    let imageRef: String?
    let imageDigest: String?
    let imageURL: String?
    let startedAt: Date?
    let finishedAt: Date?
    let createdAt: Date
    /// Set once Render has deleted the build's output, so services can no longer deploy it.
    let assetsDeletedAt: Date?

    /// The commit's short hash, the image reference, or the build's ID.
    var title: String {
        if let commitID { return String(commitID.prefix(7)) }
        if let imageRef { return imageRef }
        if let imageDigest { return String(imageDigest.prefix(19)) }
        return id
    }

    /// How long the build took, once it has finished.
    var duration: Duration? {
        guard let startedAt, let finishedAt, finishedAt >= startedAt else { return nil }
        return .seconds(finishedAt.timeIntervalSince(startedAt).rounded())
    }

    private static func nonEmpty(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty ? nil : $0 }
    }

    init(_ payload: Operations.ListBuildsInBuildSource.Output.Ok.Body.JsonPayloadPayload.BuildPayload) {
        id = payload.id
        status = payload.buildRun.map { Status(raw: $0.status ?? "") }
        commitID = Self.nonEmpty(payload.buildRun?.commitId)
        commitURL = Self.nonEmpty(payload.buildRun?.commitUrl).flatMap(URL.init(string:))
        runtime = Self.nonEmpty(payload.buildRun?.runtime)
        imageRef = Self.nonEmpty(payload.image?.ref)
        imageDigest = Self.nonEmpty(payload.image?.sha)
        imageURL = Self.nonEmpty(payload.image?.imageUrl)
        startedAt = payload.buildRun?.buildStartedAt
        finishedAt = payload.buildRun?.buildFinishedAt
        createdAt = payload.createdAt
        assetsDeletedAt = payload.assetsDeletedAt
    }
}

/// A build source's builds, newest first as Render sends them, a page at a time, and starting a new one.
///
/// The list items carry every field `GET /build-sources/{id}/builds/{buildId}` does, so there is no
/// detail read.
@MainActor
@Observable
final class BuildsStore {
    private(set) var builds: [BuildSourceBuild] = []
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    var hasMore: Bool { nextCursor != nil }

    private let client: RenderClient
    let buildSourceID: String
    private let pageSize: Int
    private var nextCursor: String?
    /// Bumped by each fresh load, so a page requested before it can't land on the new list.
    private var generation = 0

    init(client: RenderClient, buildSourceID: String, pageSize: Int = 20) {
        self.client = client
        self.buildSourceID = buildSourceID
        self.pageSize = pageSize
    }

    func load() async {
        generation += 1
        await loadPage(after: nil, generation: generation, replacing: true)
    }

    /// Which linked services a triggered build deploys to.
    enum DeployScope: Hashable, Sendable {
        /// Every linked service with autodeploy on. Render's default.
        case autodeployOnly
        /// None: the build runs and deploys nothing.
        case none
    }

    /// Set while a build is being started, so the button can't start a second one.
    private(set) var isTriggering = false
    private(set) var actionResult: ConfigActionResult?

    /// Starts a build at the head of the build source's branch.
    ///
    /// An API write to a build source, or to its env vars and secret files, doesn't build it; this is
    /// how those changes reach a build. Only git build sources can be built. Recorded live: `201` with
    /// the new build, `status: "created"`.
    func trigger(deploy: DeployScope, clearCache: Bool) async {
        guard !isTriggering else { return }
        isTriggering = true
        defer { isTriggering = false }
        actionResult = nil
        let body = Operations.TriggerBuildSourceBuild.Input.Body.JsonPayload(
            clearCache: clearCache ? .clear : .doNotClear,
            deploy: .init(serviceScope: deploy == .none ? .none : .autodeployOnly)
        )
        do {
            let output = try await client.api.triggerBuildSourceBuild(
                path: .init(buildSourceId: buildSourceID),
                body: .json(body)
            )
            switch output {
            case .created:
                break
            case .undocumented(let statusCode, _) where (200..<300).contains(statusCode):
                break
            case .undocumented(let statusCode, _):
                throw RenderError.from(statusCode: statusCode, message: nil)
            default:
                throw RenderError.server(statusCode: 500, message: "Render didn't start the build.")
            }
            actionResult = .success(deploy == .none
                ? "Build started. It won't deploy any services."
                : "Build started. Linked services with autodeploy on deploy when it succeeds.")
            await load()
        } catch {
            guard !Task.isCancelled else { return }
            actionResult = .failure(error)
        }
    }

    func clearActionResult() { actionResult = nil }

    func loadMore() async {
        guard let cursor = nextCursor, !isLoading else { return }
        await loadPage(after: cursor, generation: generation, replacing: false)
    }

    private func loadPage(after cursor: String?, generation current: Int, replacing: Bool) async {
        let client = client
        let buildSourceID = buildSourceID
        isLoading = true
        defer { if current == generation { isLoading = false } }
        do {
            let paginator = CursorPaginator(pageSize: pageSize) { cursor, limit in
                try await client.api
                    .listBuildsInBuildSource(
                        path: .init(buildSourceId: buildSourceID),
                        query: .init(cursor: cursor, limit: limit)
                    )
                    .ok.body.json
            } unwrap: { envelope in
                (BuildSourceBuild(envelope.build), envelope.cursor)
            }
            let page = try await paginator.firstPage(after: cursor)
            guard current == generation else { return }
            let known = replacing ? [] : builds
            builds = known + page.elements.filter { build in !known.contains { $0.id == build.id } }
            nextCursor = page.nextCursor
            errorMessage = nil
        } catch {
            // A cancelled request isn't a failure: keep what's on screen and say nothing.
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        hasLoaded = true
    }
}
