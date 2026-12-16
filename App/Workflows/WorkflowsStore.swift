import Foundation
import Observation
import RenderAPI

/// A workflow: a repo of task code that Render builds into versions and runs on demand.
struct WorkflowSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    /// What a task run is addressed by: `slug/task-name`. Optional in the spec, so it falls back to
    /// the name, which is what Render derives the slug from.
    let slug: String
    let repo: String
    let branch: String?
    let rootDir: String?
    let runtime: String
    let buildCommand: String
    let runCommand: String
    let region: String
    /// The version Render runs tasks against when a run doesn't name one.
    let defaultVersionID: String?
    let autoDeploy: String?
    let updatedAt: Date

    init(_ payload: Components.Schemas.WorkflowWithCursor.WorkflowPayload) {
        self.init(
            id: payload.id, name: payload.name, slug: payload.slug,
            repo: payload.buildConfig.repo, branch: payload.buildConfig.branch, rootDir: payload.buildConfig.rootDir,
            runtime: payload.buildConfig.runtime.rawValue, buildCommand: payload.buildConfig.buildCommand,
            runCommand: payload.runCommand, region: payload.region.rawValue,
            defaultVersionID: payload.defaultVersionId, autoDeploy: payload.autoDeployTrigger?.rawValue,
            updatedAt: payload.updatedAt
        )
    }

    /// What Render returns from a rename. The same fields as a listed workflow, but the generator
    /// gives the response its own types. The slug is optional in the response, and a rename keeps
    /// it, so a missing one falls back to `slug` rather than to the new name.
    init(_ payload: Operations.UpdateWorkflow.Output.Ok.Body.JsonPayload, keepingSlug slug: String) {
        self.init(
            id: payload.id, name: payload.name, slug: payload.slug.flatMap { $0.isEmpty ? nil : $0 } ?? slug,
            repo: payload.buildConfig.repo, branch: payload.buildConfig.branch, rootDir: payload.buildConfig.rootDir,
            runtime: payload.buildConfig.runtime.rawValue, buildCommand: payload.buildConfig.buildCommand,
            runCommand: payload.runCommand, region: payload.region.rawValue,
            defaultVersionID: payload.defaultVersionId, autoDeploy: payload.autoDeployTrigger?.rawValue,
            updatedAt: payload.updatedAt
        )
    }

    private init(
        id: String, name: String, slug: String?, repo: String, branch: String?, rootDir: String?,
        runtime: String, buildCommand: String, runCommand: String, region: String,
        defaultVersionID: String?, autoDeploy: String?, updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.slug = slug.flatMap { $0.isEmpty ? nil : $0 } ?? name
        self.repo = repo
        self.branch = branch.flatMap { $0.isEmpty ? nil : $0 }
        self.rootDir = rootDir.flatMap { $0.isEmpty ? nil : $0 }
        self.runtime = runtime.capitalized
        self.buildCommand = buildCommand
        self.runCommand = runCommand
        self.region = region.capitalized
        self.defaultVersionID = defaultVersionID.flatMap { $0.isEmpty ? nil : $0 }
        self.autoDeploy = autoDeploy
        self.updatedAt = updatedAt
    }

    /// The repo without its scheme, which is all a phone-width row has room for.
    var repoDisplay: String {
        repo.replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }
}

/// Lists the workspace's workflows.
///
/// Workspace-wide rather than scoped to the active project, like env groups: a workflow can carry an
/// `environmentId`, but most don't, and filtering would hide every workflow that has none.
@MainActor
@Observable
final class WorkflowsStore {
    private(set) var workflows: [WorkflowSummary] = []
    /// Where the list stopped, when Render has more than it holds.
    private(set) var truncatedAt: Int?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    /// "Deleted …", once a workflow's screen has deleted it and closed.
    private(set) var actionResult: ProjectActionResult?

    /// Changes made on a workflow's screen while a load was in flight. That load's answer may be
    /// older than them, so they're applied over it.
    private var changedSinceLoad: [String: WorkflowSummary] = [:]
    private var removedSinceLoad: Set<String> = []

    private let client: RenderClient
    private let ownerID: String
    private let pageSize: Int

    init(client: RenderClient, ownerID: String, pageSize: Int = 100) {
        self.client = client
        self.ownerID = ownerID
        self.pageSize = pageSize
    }

    var sortedWorkflows: [WorkflowSummary] {
        workflows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Drains every page: a workspace has a handful of workflows, not hundreds.
    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        // A load starting now fetches after any earlier change, so it has nothing to apply over it.
        changedSinceLoad = [:]
        removedSinceLoad = []

        do {
            let listed = try await makePaginator().collect()
            workflows = listed.elements
                .filter { !removedSinceLoad.contains($0.id) }
                .map { changedSinceLoad[$0.id] ?? $0 }
            truncatedAt = listed.truncatedAt
            errorMessage = nil
            hasLoaded = true
        } catch {
            guard !Task.isCancelled else { return }
            // Keep what's on screen: "no workflows" and "couldn't ask" are different answers.
            errorMessage = RenderError.wrapping(error).errorDescription
        }
    }

    /// Takes a rename made on a workflow's screen, so the list shows it without a reload.
    func replace(_ workflow: WorkflowSummary) {
        changedSinceLoad[workflow.id] = workflow
        guard let index = workflows.firstIndex(where: { $0.id == workflow.id }) else { return }
        workflows[index] = workflow
    }

    /// Takes a workflow deleted on its own screen out of the list.
    func remove(_ workflow: WorkflowSummary) {
        workflows.removeAll { $0.id == workflow.id }
        removedSinceLoad.insert(workflow.id)
        changedSinceLoad[workflow.id] = nil
        actionResult = ProjectActionResult(message: "Deleted \(workflow.name).", isFailure: false)
    }

    func dismissActionResult() {
        actionResult = nil
    }

    private func makePaginator() -> CursorPaginator<Components.Schemas.WorkflowWithCursor, WorkflowSummary> {
        let client = client
        let ownerID = ownerID
        return CursorPaginator(pageSize: pageSize) { cursor, limit in
            try await client.api
                .listWorkflows(query: .init(ownerId: [ownerID], cursor: cursor, limit: limit))
                .ok.body.json ?? []
        } unwrap: { envelope in
            (WorkflowSummary(envelope.workflow), envelope.cursor)
        }
    }
}
