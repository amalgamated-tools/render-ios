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
    private(set) var services: [LinkedService]
    let createdAt: Date
    let updatedAt: Date

    /// This source with a different set of linked services, kept sorted by name.
    func withServices(_ links: [LinkedService]) -> BuildSource {
        var copy = self
        copy.services = links.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return copy
    }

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

/// The workspace's build sources, and the edits, deletes and links made to them.
///
/// What the live API showed (render-sdk-conformance, 2026-12-16), which shaped the writes:
/// - A service links by a service PATCH that sets `buildSourceId`. There is no way back that fits a
///   phone: `null` is ignored, `""` gets a 400, and Render detaches a service only when the PATCH
///   gives it a whole new repo or image with runtime and commands. So the app links and never
///   detaches.
/// - Deleting a build source that services still deploy from gets a 409, explained in plain words.
/// - Render never reports which env groups a build source is linked to, so the app offers link and
///   unlink over every group and doesn't pretend to know the current set. Both are safe to repeat:
///   a second link answers 200 and a second unlink 204.
/// - A cleared optional field is sent as `""` and Render unsets it; a blank name gets a 400.
///
/// What the live API showed, which shaped this:
/// - render-openapi's conformance run (2026-12-13) recorded a populated list and every build source
///   endpoint. Runtime, region and build status are free text (`Scripts/build-source-quirks.py`), so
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
    /// True while an edit, delete or link is waiting on Render.
    private(set) var isWriting = false
    /// The last write's result, with the build source it was for. One store serves every detail
    /// screen, so a write that finishes after the user moved on mustn't show on another source.
    private var lastResult: (buildSourceID: String, result: ConfigActionResult)?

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

    /// The last write's result, if it was for this build source.
    func actionResult(for buildSourceID: String) -> ConfigActionResult? {
        lastResult?.buildSourceID == buildSourceID ? lastResult?.result : nil
    }

    /// Clears the last result if it was for this build source, leaving another source's alone.
    func clearActionResult(for buildSourceID: String) {
        if lastResult?.buildSourceID == buildSourceID { lastResult = nil }
    }

    private func report(_ result: ConfigActionResult, for buildSourceID: String) {
        lastResult = (buildSourceID, result)
    }

    // MARK: - Writes

    /// Saves an edit, sending only the fields that changed.
    /// - Returns: `nil` once saved, or the message to show in the sheet, which stays open so the
    ///   edits aren't lost.
    func save(_ edit: BuildSourceEdit) async -> String? {
        guard !isWriting else { return "Another change is still running." }
        if let problem = edit.problem { return problem }
        guard let body = edit.requestBody else { return nil }
        isWriting = true
        clearActionResult(for: edit.id)
        defer { isWriting = false }
        let saved: Operations.UpdateBuildSource.Output.Ok.Body.JsonPayload
        do {
            saved = try await client.api.updateBuildSource(
                path: .init(buildSourceId: edit.id),
                body: .json(body)
            ).ok.body.json
        } catch {
            await load()
            return RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        // Show Render's reply straight away, so a reload that fails afterwards can't leave the
        // pre-edit values on screen for the next Edit to start from.
        if let updated = Self.buildSource(from: saved) {
            generation += 1
            sources = (sources.filter { $0.id != updated.id } + [updated])
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        await load()
        report(.success("Saved. It takes effect on the next build."), for: edit.id)
        return nil
    }

    /// Creates a build source.
    /// - Returns: The new source's ID once created, or the message to show in the sheet, which
    ///   stays open so the draft isn't lost.
    func create(_ draft: BuildSourceDraft) async -> Result<String, CreateFailure> {
        guard !isWriting else { return .failure(.init(message: "Another change is still running.")) }
        if let problem = draft.problem(existingNames: sources.map(\.name)) {
            return .failure(.init(message: problem))
        }
        isWriting = true
        defer { isWriting = false }
        let created: Operations.CreateBuildSource.Output.Created.Body.JsonPayload?
        do {
            created = try await client.api.createBuildSource(body: .json(draft.requestBody(ownerID: ownerID)))
                .created.body.json
        } catch {
            // A 201 whose body doesn't match the spec still made the source: find it by name below
            // rather than report a failure the user would retry into a 409.
            guard case .decoding = RenderError.wrapping(error) else {
                return .failure(.init(message: Self.createFailureMessage(error, draft: draft)))
            }
            created = nil
        }
        // Show the new source straight away, so it's there to open even if the reload fails.
        let new = created.flatMap { Self.buildSource(from: $0) }
        if let new {
            generation += 1
            sources = (sources.filter { $0.id != new.id } + [new])
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        await load()
        // A reload that worked can still miss the new source, if Render's list lags the create or
        // stops at the limit. Keep Render's reply then, so the detail screen opened next finds it.
        if let new, !sources.contains(where: { $0.id == new.id }) {
            sources = (sources + [new])
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = new?.id ?? sources.first(where: { $0.name == name })?.id else {
            return .failure(.init(
                message: "Created \(name), but Render's reply couldn't be read. Pull to refresh to see it.",
                isCreated: true
            ))
        }
        return .success(id)
    }

    struct CreateFailure: Error, Equatable {
        let message: String
        /// True when Render made the source but the app couldn't read it back: the sheet closes and
        /// the list shows the message, rather than offering a retry that would hit a 409.
        var isCreated = false
    }

    private static func createFailureMessage(_ error: any Error, draft: BuildSourceDraft) -> String {
        switch RenderError.wrapping(error) {
        case .client(statusCode: 409, _):
            return "A build source with that name already exists."
        case .notFound where draft.kind == .git:
            // Render answers a repo it can't reach with a 404 about the GitHub API, which the
            // middleware turns into a bare "Not found."
            return "Render can't reach that repository. Check the URL, and that Render's Git app can see it."
        case let wrapped:
            return wrapped.errorDescription ?? "Something went wrong."
        }
    }

    /// A create or PATCH reply has the same fields as a list item but its own generated type, so it
    /// goes through JSON. `nil` if the shapes ever drift apart; the reload after the write covers that.
    private static func buildSource(from reply: some Encodable) -> BuildSource? {
        typealias Item = Operations.ListBuildSources.Output.Ok.Body.JsonPayloadPayload.BuildSourcePayload
        guard let data = try? JSONEncoder().encode(reply),
              let item = try? JSONDecoder().decode(Item.self, from: data)
        else { return nil }
        return BuildSource(item)
    }

    /// Deletes a build source. One that's already gone counts as deleted.
    /// - Returns: True once it's gone.
    func delete(id: String) async -> Bool {
        guard !isWriting else { return false }
        isWriting = true
        clearActionResult(for: id)
        defer { isWriting = false }
        do {
            _ = try await client.api.deleteBuildSource(path: .init(buildSourceId: id)).noContent
        } catch {
            switch RenderError.wrapping(error) {
            case .notFound:
                break
            case .client(statusCode: 409, _):
                report(ConfigActionResult(
                    message: "Services still deploy from this build source. Move them to their own repo or image on the Render Dashboard, then delete it.",
                    isFailure: true,
                    offersDeploy: false
                ), for: id)
                return false
            default:
                report(.failure(error), for: id)
                return false
            }
        }
        // A refresh already in flight would put the deleted source back from its older reply.
        generation += 1
        sources.removeAll { $0.id == id }
        return true
    }

    /// Points a service at this build source, so it deploys what the source builds.
    /// - Returns: True once Render has linked it.
    func link(serviceID: String, serviceName: String, to buildSourceID: String) async -> Bool {
        guard !isWriting else { return false }
        isWriting = true
        clearActionResult(for: buildSourceID)
        defer { isWriting = false }
        do {
            _ = try await client.api.updateService(
                path: .init(serviceId: serviceID),
                body: .json(.init(buildSourceId: buildSourceID))
            ).ok
        } catch {
            report(.failure(error), for: buildSourceID)
            return false
        }
        // Show the link straight away, so a reload that fails afterwards can't leave the old links
        // on screen and the picker offering the service again. A service deploys from one build
        // source, so it leaves any other source it was linked to.
        generation += 1
        let link = BuildSource.LinkedService(id: serviceID, name: serviceName)
        sources = sources.map { source in
            let others = source.services.filter { $0.id != serviceID }
            return source.withServices(source.id == buildSourceID ? others + [link] : others)
        }
        await load()
        report(.success("Linked \(serviceName). It deploys from the next build."), for: buildSourceID)
        return true
    }

    /// Makes an env group's variables available while this build source builds.
    func linkEnvGroup(id groupID: String, name: String, to buildSourceID: String) async -> Bool {
        await groupWrite("Linked \(name). It takes effect on the next build.", for: buildSourceID) {
            _ = try await $0.linkEnvGroupToBuildSource(
                path: .init(buildSourceId: buildSourceID, envGroupId: groupID)
            ).ok
        }
    }

    /// Stops an env group's variables reaching this build source's builds.
    func unlinkEnvGroup(id groupID: String, name: String, from buildSourceID: String) async -> Bool {
        await groupWrite("Unlinked \(name). It takes effect on the next build.", for: buildSourceID) {
            _ = try await $0.unlinkEnvGroupFromBuildSource(
                path: .init(buildSourceId: buildSourceID, envGroupId: groupID)
            ).noContent
        }
    }

    private func groupWrite(
        _ message: String,
        for buildSourceID: String,
        _ call: (Client) async throws -> Void
    ) async -> Bool {
        guard !isWriting else { return false }
        isWriting = true
        clearActionResult(for: buildSourceID)
        defer { isWriting = false }
        do {
            try await call(client.api)
        } catch {
            report(.failure(error), for: buildSourceID)
            return false
        }
        report(.success(message), for: buildSourceID)
        return true
    }
}
