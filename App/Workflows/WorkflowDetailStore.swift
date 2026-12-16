import Foundation
import Observation
import RenderAPI

/// One build of a workflow's repo, named after the commit it was built from.
struct WorkflowVersionSummary: Identifiable, Hashable, Sendable {
    enum Status: String, Sendable {
        case created, building, registering, buildFailed, registrationFailed, ready

        var title: String {
            switch self {
            case .created: "Created"
            case .building: "Building"
            case .registering: "Registering"
            case .buildFailed: "Build Failed"
            case .registrationFailed: "Registration Failed"
            case .ready: "Ready"
            }
        }

        var isInProgress: Bool { self == .created || self == .building || self == .registering }
        var isFailure: Bool { self == .buildFailed || self == .registrationFailed }
    }

    let id: String
    let name: String
    let status: Status
    let createdAt: Date

    init(_ payload: Components.Schemas.WorkflowVersionWithCursor.WorkflowVersionPayload) {
        id = payload.id
        name = payload.name
        createdAt = payload.createdAt
        status = switch payload.status {
        case .created: .created
        case .building: .building
        case .registering: .registering
        case .buildFailed: .buildFailed
        case .registrationFailed: .registrationFailed
        case .ready: .ready
        }
    }
}

/// A task or a flow a workflow version registered. The two share a shape in the API and on screen.
struct WorkflowEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let versionID: String?
}

/// A workflow's versions, and the tasks and flows of the version that currently runs.
///
/// **Which version's tasks.** `GET /tasks?workflowId=` answers with the tasks of *every* version,
/// so a workflow built ten times lists each task ten times. The screen shows the default version's —
/// the one a run uses when it doesn't name one — and falls back to the newest ready version when the
/// workflow doesn't say. Versions that are still building or failed registered nothing runnable.
/// Once the version is chosen, only its tasks and flows are fetched.
@MainActor
@Observable
final class WorkflowDetailStore {
    private(set) var versions: [WorkflowVersionSummary] = []
    private(set) var tasks: [WorkflowEntry] = []
    private(set) var flows: [WorkflowEntry] = []
    /// The lists that stopped at the paginator's limit, in the order the screen shows them.
    private(set) var truncatedLists: [String] = []
    /// Where those lists stopped.
    private(set) var truncatedAt = 0
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?

    /// Refreshed on every load, so a deploy that changes the default version shows up.
    private(set) var workflow: WorkflowSummary
    /// The version whose tasks and flows are shown. Kept apart from `currentVersion` because the
    /// default version can be one the versions list doesn't include.
    private(set) var currentVersionID: String?
    private(set) var isSaving = false
    private(set) var actionResult: ProjectActionResult?
    /// Set once Render has deleted the workflow, so the screen closes and nothing reloads it.
    private(set) var isDeleted = false

    /// A rename made while a load was in flight. That load's copy of the workflow may be older, so
    /// this wins over it.
    private var renamedSinceLoad: WorkflowSummary?
    private let client: RenderClient
    private let pageSize: Int
    private let onChange: (WorkflowSummary) -> Void
    private let onDelete: (WorkflowSummary) -> Void

    init(
        client: RenderClient,
        workflow: WorkflowSummary,
        pageSize: Int = 100,
        onChange: @escaping (WorkflowSummary) -> Void = { _ in },
        onDelete: @escaping (WorkflowSummary) -> Void = { _ in }
    ) {
        self.client = client
        self.workflow = workflow
        self.pageSize = pageSize
        self.onChange = onChange
        self.onDelete = onDelete
    }

    /// The version whose tasks and flows are shown, when the versions list includes it.
    var currentVersion: WorkflowVersionSummary? {
        currentVersionID.flatMap { id in versions.first { $0.id == id } }
    }

    /// The default version, else the newest ready one. Builds still in progress or failed registered
    /// nothing runnable.
    nonisolated static func currentVersionID(
        workflow: WorkflowSummary, versions: [WorkflowVersionSummary]
    ) -> String? {
        workflow.defaultVersionID
            ?? versions.sorted { $0.createdAt > $1.createdAt }.first { $0.status == .ready }?.id
    }

    func load() async {
        guard !isLoading, !isDeleted else { return }
        isLoading = true
        defer { isLoading = false }
        // A load starting now fetches after any earlier rename, so it has nothing to apply over it.
        renamedSinceLoad = nil

        do {
            // First the workflow and its versions, to know which version is current.
            async let refreshed = fetchWorkflow()
            async let loadedVersions = fetchVersions()
            let (latest, allVersions) = try await (refreshed, loadedVersions)
            // Staged, not stored yet: if a list below fails, the screen keeps the workflow that
            // matches the versions, tasks and flows it already shows.
            let staged = latest ?? workflow
            let versionID = Self.currentVersionID(workflow: staged, versions: allVersions.elements)

            // Then only that version's tasks and flows, rather than every build's and filtering
            // after, which a long history could push past the paginator's cap.
            async let loadedTasks = fetchTasks(versionID: versionID)
            async let loadedFlows = fetchFlows(versionID: versionID)
            let (allTasks, allFlows) = try await (loadedTasks, loadedFlows)
            guard !isDeleted else { return }

            workflow = renamedSinceLoad ?? staged
            versions = allVersions.elements.sorted { $0.createdAt > $1.createdAt }
            currentVersionID = versionID
            tasks = Self.entries(allTasks.elements, in: versionID)
            flows = Self.entries(allFlows.elements, in: versionID)
            truncatedLists = [("tasks", allTasks), ("flows", allFlows)].filter { !$0.1.isComplete }.map(\.0)
                + (allVersions.isComplete ? [] : ["versions"])
            truncatedAt = allVersions.limit
            errorMessage = nil
            hasLoaded = true
        } catch {
            guard !Task.isCancelled else { return }
            // Once the workflow is deleted, its loads can only fail, and the screen is closing.
            guard !isDeleted else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
        }
    }

    // MARK: - Renaming and deleting

    /// Renames the workflow. Render keeps its slug, so code that starts its tasks and flows by
    /// `slug/name` keeps working. Render accepts a blank name, so the app refuses one itself.
    func rename(to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSaving, !isDeleted, !name.isEmpty, name != workflow.name else { return }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            let updated = try await client.api.updateWorkflow(
                path: .init(workflowId: workflow.id),
                body: .json(.init(name: name))
            ).ok.body.json
            workflow = WorkflowSummary(updated, keepingSlug: workflow.slug)
            renamedSinceLoad = workflow
            onChange(workflow)
            actionResult = ProjectActionResult(message: "Renamed to \(workflow.name).", isFailure: false)
        } catch {
            actionResult = .failure(error)
        }
    }

    /// Deletes the workflow. A workflow that's already gone counts as deleted.
    /// - Returns: True once the workflow is gone.
    func delete() async -> Bool {
        guard !isSaving, !isDeleted else { return false }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            try await client.api.deleteWorkflow(path: .init(workflowId: workflow.id)).expectSuccess()
        } catch {
            guard case .notFound = RenderError.wrapping(error) else {
                actionResult = .failure(error)
                return false
            }
        }
        isDeleted = true
        onDelete(workflow)
        return true
    }

    func dismissActionResult() {
        actionResult = nil
    }

    /// The entries of one version, by name. With no version known there's nothing to pick by, so
    /// duplicates are collapsed by name instead of being shown once per build.
    private static func entries(_ all: [WorkflowEntry], in versionID: String?) -> [WorkflowEntry] {
        let chosen: [WorkflowEntry]
        if let versionID {
            chosen = all.filter { $0.versionID == versionID }
        } else {
            var seen = Set<String>()
            chosen = all.filter { seen.insert($0.name).inserted }
        }
        return chosen.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Fetching

    /// The workflow as it is now, or nil if Render no longer lists it (the screen keeps what it had).
    private func fetchWorkflow() async throws -> WorkflowSummary? {
        try await client.api
            .listWorkflows(query: .init(workflowID: [workflow.id], limit: 1))
            .ok.body.json?.first.map { WorkflowSummary($0.workflow) }
    }

    private func fetchVersions() async throws -> CollectedList<WorkflowVersionSummary> {
        let client = client
        let workflowID = workflow.id
        return try await CursorPaginator<Components.Schemas.WorkflowVersionWithCursor, WorkflowVersionSummary>(
            pageSize: pageSize
        ) { cursor, limit in
            try await client.api
                .listWorkflowVersions(query: .init(workflowID: [workflowID], cursor: cursor, limit: limit))
                .ok.body.json ?? []
        } unwrap: { envelope in
            (WorkflowVersionSummary(envelope.workflowVersion), envelope.cursor)
        }.collect()
    }

    /// One version's tasks, or every version's when none is known (collapsed by name afterwards).
    private func fetchTasks(versionID: String?) async throws -> CollectedList<WorkflowEntry> {
        let client = client
        let workflowID = workflow.id
        return try await CursorPaginator<Components.Schemas.TaskWithCursor, WorkflowEntry>(
            pageSize: pageSize
        ) { cursor, limit in
            let query: Operations.ListTasks.Input.Query = if let versionID {
                .init(workflowVersionId: [versionID], cursor: cursor, limit: limit)
            } else {
                .init(workflowId: [workflowID], cursor: cursor, limit: limit)
            }
            return try await client.api.listTasks(query: query).ok.body.json ?? []
        } unwrap: { envelope in
            let task = envelope.task
            return (WorkflowEntry(id: task.id, name: task.name, versionID: task.workflowVersionId), envelope.cursor)
        }.collect()
    }

    private func fetchFlows(versionID: String?) async throws -> CollectedList<WorkflowEntry> {
        let client = client
        let workflowID = workflow.id
        return try await CursorPaginator<Components.Schemas.FlowWithCursor, WorkflowEntry>(
            pageSize: pageSize
        ) { cursor, limit in
            let query: Operations.ListFlows.Input.Query = if let versionID {
                .init(workflowVersionId: [versionID], cursor: cursor, limit: limit)
            } else {
                .init(workflowId: [workflowID], cursor: cursor, limit: limit)
            }
            return try await client.api.listFlows(query: query).ok.body.json
        } unwrap: { envelope in
            let flow = envelope.flow
            return (WorkflowEntry(id: flow.id, name: flow.name, versionID: flow.workflowVersionId), envelope.cursor)
        }.collect()
    }
}
