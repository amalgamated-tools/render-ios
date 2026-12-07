import Foundation
import Observation
import RenderAPI
import SwiftUI

// MARK: - Models

/// A sandbox as the app shows it. The list and detail responses carry the same fields, inlined
/// separately, so this flattens them into one value.
struct Sandbox: Identifiable, Hashable, Sendable {
    let id: String
    /// Optional on Render's side; ``displayName`` falls back to the ID.
    let name: String?
    let groupID: String?
    /// Render's raw status (`creating`, `running`, `suspending`, `suspended`, `resuming`, `errored`,
    /// `terminated`, or a newer one).
    let status: String
    let plan: String
    let region: String
    /// The network policy's type (`allow-all`, `deny-all`, `allow-list`, or a newer one).
    let networkPolicy: String
    /// The domains an `allow-list` policy lets through.
    let allowedDomains: [String]
    let timeoutSeconds: Int
    /// 0 when idle suspension is off.
    let idleTimeoutSeconds: Int
    let createdAt: Date
    let terminatedAt: Date?

    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }
    var isTerminated: Bool { status == "terminated" }
    /// A status Render moves on from by itself, so the detail screen keeps checking.
    var isTransitional: Bool { ["creating", "suspending", "resuming"].contains(status) }
    /// Render suspends only a running sandbox; one already on its way down has nothing to suspend.
    var canSuspend: Bool { status == "running" }
    var canTerminate: Bool { !isTerminated }
}

extension Sandbox {
    init(_ payload: Components.Schemas.SandboxWithCursor.SandboxPayload) {
        self.init(
            id: payload.id, name: payload.name, groupID: payload.sandboxGroupId, status: payload.status,
            plan: payload.plan.value1?.rawValue ?? payload.plan.value2 ?? "",
            region: payload.region, networkPolicy: payload.networkPolicy._type,
            allowedDomains: payload.networkPolicy.rules?.map(\.domain) ?? [],
            timeoutSeconds: payload.timeoutSeconds, idleTimeoutSeconds: payload.idleTimeoutSeconds,
            createdAt: payload.createdAt, terminatedAt: payload.terminatedAt
        )
    }

    init(_ payload: Operations.RetrieveSandbox.Output.Ok.Body.JsonPayload.Value1Payload) {
        self.init(
            id: payload.id, name: payload.name, groupID: payload.sandboxGroupId, status: payload.status,
            plan: payload.plan.value1?.rawValue ?? payload.plan.value2 ?? "",
            region: payload.region, networkPolicy: payload.networkPolicy._type,
            allowedDomains: payload.networkPolicy.rules?.map(\.domain) ?? [],
            timeoutSeconds: payload.timeoutSeconds, idleTimeoutSeconds: payload.idleTimeoutSeconds,
            createdAt: payload.createdAt, terminatedAt: payload.terminatedAt
        )
    }
}

/// A command run in a sandbox, or a file transfer to or from it.
struct SandboxExecution: Identifiable, Hashable, Sendable {
    let id: String
    /// `runs` or `files`, or a newer one.
    let type: String
    /// `sync`, `stream`, `upload`, `download`, or a newer one.
    let operation: String
    let command: String?
    let startedAt: Date
    let stoppedAt: Date?
    /// Render leaves this out for a command it stopped, and often for one that finished too.
    let exitCode: Int?

    var isRunning: Bool { stoppedAt == nil }
    /// Render can stop a running command, but not a file upload or download.
    var canStop: Bool { isRunning && type == "runs" }

    init(id: String, type: String, operation: String, command: String?, startedAt: Date, stoppedAt: Date?, exitCode: Int?) {
        self.id = id
        self.type = type
        self.operation = operation
        self.command = command
        self.startedAt = startedAt
        self.stoppedAt = stoppedAt
        self.exitCode = exitCode
    }

    init(_ payload: Components.Schemas.ExecutionWithCursor.ExecutionPayload) {
        self.init(id: payload.id, type: payload._type, operation: payload.operation, command: payload.command,
                  startedAt: payload.startedAt, stoppedAt: payload.stoppedAt, exitCode: payload.exitCode)
    }

    init(_ payload: Operations.RetrieveSandboxExecution.Output.Ok.Body.JsonPayload) {
        self.init(id: payload.id, type: payload._type, operation: payload.operation, command: payload.command,
                  startedAt: payload.startedAt, stoppedAt: payload.stoppedAt, exitCode: payload.exitCode)
    }
}

/// A sandbox group: the region, images and snapshots a set of sandboxes share.
struct SandboxGroup: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let region: String
    let isDefault: Bool
    let concurrencyLimit: Int
    let createdAt: Date
}

extension SandboxGroup {
    init(_ payload: Components.Schemas.SandboxGroupWithCursor.SandboxGroupPayload) {
        self.init(id: payload.id, name: payload.name, region: payload.region, isDefault: payload.isDefault,
                  concurrencyLimit: payload.concurrencyLimit, createdAt: payload.createdAt)
    }

    init(_ payload: Operations.RetrieveSandboxGroup.Output.Ok.Body.JsonPayload) {
        self.init(id: payload.id, name: payload.name, region: payload.region, isDefault: payload.isDefault,
                  concurrencyLimit: payload.concurrencyLimit, createdAt: payload.createdAt)
    }
}

/// A saved copy of a sandbox that new sandboxes can start from.
struct SandboxSnapshot: Identifiable, Hashable, Sendable {
    let id: String
    let name: String?
    let sourceSandboxID: String
    /// `filesystem` or `runtime`, or a newer one.
    let kind: String
    /// `creating`, `available`, `failed`, or a newer one.
    let status: String
    let plan: String
    let requestedAt: Date
    let capturedAt: Date?
    let expiresAt: Date
    let sizeBytes: Int64?
    let error: String?

    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? id }

    init(id: String, name: String?, sourceSandboxID: String, kind: String, status: String, plan: String,
         requestedAt: Date, capturedAt: Date?, expiresAt: Date, sizeBytes: Int64?, error: String?) {
        self.id = id
        self.name = name
        self.sourceSandboxID = sourceSandboxID
        self.kind = kind
        self.status = status
        self.plan = plan
        self.requestedAt = requestedAt
        self.capturedAt = capturedAt
        self.expiresAt = expiresAt
        self.sizeBytes = sizeBytes
        self.error = error
    }

    init(_ payload: Components.Schemas.SandboxSnapshotWithCursor.SnapshotPayload) {
        self.init(id: payload.id, name: payload.name, sourceSandboxID: payload.sourceSandboxId, kind: payload.kind,
                  status: payload.status, plan: payload.plan.value1?.rawValue ?? payload.plan.value2 ?? "",
                  requestedAt: payload.requestedAt, capturedAt: payload.capturedAt, expiresAt: payload.expiresAt,
                  sizeBytes: payload.sizeBytes, error: payload.error)
    }

    init(_ payload: Operations.RetrieveSandboxSnapshot.Output.Ok.Body.JsonPayload) {
        self.init(id: payload.id, name: payload.name, sourceSandboxID: payload.sourceSandboxId, kind: payload.kind,
                  status: payload.status, plan: payload.plan.value1?.rawValue ?? payload.plan.value2 ?? "",
                  requestedAt: payload.requestedAt, capturedAt: payload.capturedAt, expiresAt: payload.expiresAt,
                  sizeBytes: payload.sizeBytes, error: payload.error)
    }
}

/// An image built from a container image, for sandboxes to run.
struct SandboxBuild: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    /// The source image as `repository/image:tag` or `repository/image@digest`.
    let source: String
    let sourceDigest: String
    /// `pending`, `running`, `succeeded`, `failed`, or a newer one.
    let status: String
    /// Render's machine-readable reason a build failed, such as `image_pull_failed`.
    let failureCode: String?
    /// Detail for the failure, which may include the registry's error text.
    let failureReason: String?
    let createdAt: Date
    let finishedAt: Date?

    init(id: String, name: String, source: String, sourceDigest: String, status: String,
         failureCode: String? = nil, failureReason: String?, createdAt: Date, finishedAt: Date?) {
        self.id = id
        self.name = name
        self.source = source
        self.sourceDigest = sourceDigest
        self.status = status
        self.failureCode = failureCode
        self.failureReason = failureReason
        self.createdAt = createdAt
        self.finishedAt = finishedAt
    }

    init(_ payload: Components.Schemas.SandboxBuildWithCursor.BuildPayload) {
        let source = payload.source
        self.init(id: payload.id, name: payload.name,
                  source: Self.imageReference(repository: source.repository, image: source.image,
                                              reference: source.reference),
                  sourceDigest: payload.sourceDigest, status: payload.status, failureCode: payload.failureCode,
                  failureReason: payload.failureReason, createdAt: payload.createdAt, finishedAt: payload.finishedAt)
    }

    init(_ payload: Operations.RetrieveSandboxBuild.Output.Ok.Body.JsonPayload) {
        let source = payload.source
        self.init(id: payload.id, name: payload.name,
                  source: Self.imageReference(repository: source.repository, image: source.image,
                                              reference: source.reference),
                  sourceDigest: payload.sourceDigest, status: payload.status, failureCode: payload.failureCode,
                  failureReason: payload.failureReason, createdAt: payload.createdAt, finishedAt: payload.finishedAt)
    }

    /// A tag joins with `:` and a digest with `@`. Tags can't contain `:`, and digests always do
    /// (`sha256:…`).
    static func imageReference(repository: String, image: String, reference: String) -> String {
        "\(repository)/\(image)\(reference.contains(":") ? "@" : ":")\(reference)"
    }

    /// The main explanation for a failed build, chosen by its failure code as Render asks. A code
    /// the app doesn't know is treated as `internal_error`, also as Render asks. Nil when the build
    /// carries no code.
    var failureSummary: String? {
        guard let failureCode else { return nil }
        return switch failureCode {
        case "image_pull_failed": "Render couldn't pull the source image."
        default: "The build failed because of an error on Render's side."
        }
    }
}

// MARK: - Display

/// Readable names and tints for the open sets of raw values. Unknown values still render, named
/// from their raw text, so a value Render adds later shows up instead of breaking the screen.
enum SandboxDisplay {
    static func statusName(_ raw: String) -> String {
        humanized(raw)
    }

    static func statusTint(_ raw: String) -> Color {
        switch raw {
        case "running": .green
        case "creating", "resuming": .blue
        case "suspending", "suspended": .orange
        case "errored": .red
        default: .secondary
        }
    }

    static func statusImage(_ raw: String) -> String {
        switch raw {
        case "running": "play.circle.fill"
        case "creating", "resuming": "arrow.triangle.2.circlepath"
        case "suspending", "suspended": "pause.circle.fill"
        case "errored": "exclamationmark.triangle.fill"
        case "terminated": "stop.circle"
        default: "circle.dashed"
        }
    }

    /// Snapshot and build statuses share these.
    static func artifactTint(_ raw: String) -> Color {
        switch raw {
        case "available", "succeeded": .green
        case "creating", "pending", "running": .blue
        case "failed": .red
        default: .secondary
        }
    }

    static func artifactImage(_ raw: String) -> String {
        switch raw {
        case "available", "succeeded": "checkmark.circle.fill"
        case "creating", "pending", "running": "arrow.triangle.2.circlepath"
        case "failed": "xmark.octagon.fill"
        default: "circle.dashed"
        }
    }

    static func networkPolicyName(_ raw: String) -> String {
        switch raw {
        case "allow-all": "Allow All"
        case "deny-all": "Deny All"
        case "allow-list": "Allow List"
        default: humanized(raw)
        }
    }

    /// `runs`/`sync` → "Run", `files`/`upload` → "File upload".
    static func executionKind(_ execution: SandboxExecution) -> String {
        switch (execution.type, execution.operation) {
        case ("runs", "sync"): "Run"
        case ("runs", "stream"): "Streamed run"
        case ("files", "upload"): "File upload"
        case ("files", "download"): "File download"
        default: humanized(execution.type) + " · " + humanized(execution.operation)
        }
    }

    /// 1800 → "30 min". Zero reads as "Off", the API's meaning for an idle timeout of 0.
    static func duration(seconds: Int) -> String {
        guard seconds > 0 else { return "Off" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    /// `in-progress` or `in_progress` → "In progress".
    static func humanized(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// The outcome of a sandbox action, shared by every sandbox screen.
struct SandboxActionResult: Identifiable, ActionOutcome {
    let id = UUID()
    let message: String
    let isFailure: Bool
}

private func message(for error: any Error) -> String {
    RenderError.wrapping(error).errorDescription ?? "Something went wrong."
}

// MARK: - The list

/// The workspace's sandboxes and sandbox groups.
@MainActor
@Observable
final class SandboxesStore {
    /// Sorted newest first.
    private(set) var sandboxes: [Sandbox] = []
    /// Sorted with the default group first, then by name.
    private(set) var groups: [SandboxGroup] = []
    /// Where the sandbox list stopped, when Render has more than it holds.
    private(set) var truncatedAt: Int?
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?
    private(set) var groupsErrorMessage: String?
    /// Render leaves terminated sandboxes out unless asked, and a busy workspace has many.
    var showsTerminated = false {
        didSet {
            guard showsTerminated != oldValue else { return }
            sandboxes = []
            truncatedAt = nil
            hasLoaded = false
        }
    }

    private let client: RenderClient
    let ownerID: String
    /// Bumped by every load, so an older load that finishes late can't overwrite a newer one.
    private var generation = 0

    init(client: RenderClient, ownerID: String) {
        self.client = client
        self.ownerID = ownerID
    }

    func load() async {
        generation += 1
        let current = generation
        async let sandboxes: Void = loadSandboxes(generation: current)
        async let groups: Void = loadGroups(generation: current)
        _ = await (sandboxes, groups)
        if current == generation { hasLoaded = true }
    }

    private func loadSandboxes(generation current: Int) async {
        let client = client
        let ownerID = ownerID
        let status: Operations.ListSandboxes.Input.Query.StatusPayload? = showsTerminated ? [.terminated] : nil
        do {
            let paginator = CursorPaginator(pageSize: 100) { cursor, limit in
                try await client.api
                    .listSandboxes(query: .init(ownerId: ownerID, cursor: cursor, limit: limit, status: status))
                    .ok.body.json
            } unwrap: { envelope in
                (Sandbox(envelope.sandbox), envelope.cursor)
            }
            let listed = try await paginator.collect(limit: 500)
            guard current == generation else { return }
            truncatedAt = listed.truncatedAt
            sandboxes = listed.elements.sorted { $0.createdAt > $1.createdAt }
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = message(for: error)
        }
    }

    private func loadGroups(generation current: Int) async {
        let client = client
        let ownerID = ownerID
        do {
            let paginator = CursorPaginator(pageSize: 100) { cursor, limit in
                try await client.api
                    .listSandboxGroups(query: .init(ownerId: ownerID, cursor: cursor, limit: limit))
                    .ok.body.json
            } unwrap: { envelope in
                (SandboxGroup(envelope.sandboxGroup), envelope.cursor)
            }
            let listed = try await paginator.collect(limit: 500)
            guard current == generation else { return }
            groups = listed.elements.sorted {
                if $0.isDefault != $1.isDefault { return $0.isDefault }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            groupsErrorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            groupsErrorMessage = message(for: error)
        }
    }

    /// The group a sandbox belongs to, for its row.
    func group(for sandbox: Sandbox) -> SandboxGroup? {
        groups.first { $0.id == sandbox.groupID }
    }

    /// Takes a change made on the detail screen, so the list doesn't show stale values. A sandbox
    /// that leaves the list's filter (terminated while active ones are shown) drops out. A load
    /// already in flight was started before the change, so it's discarded.
    func replace(_ sandbox: Sandbox) {
        guard let index = sandboxes.firstIndex(where: { $0.id == sandbox.id }) else { return }
        generation += 1
        if sandbox.isTerminated != showsTerminated {
            sandboxes.remove(at: index)
        } else {
            sandboxes[index] = sandbox
        }
    }
}

// MARK: - A sandbox

/// One sandbox: its details and recent executions, with suspend, terminate and stopping an
/// execution.
///
/// The executions load alongside the details but fail on their own, so one error can't hide the
/// other. While the sandbox is creating, suspending or resuming, the screen keeps checking.
@MainActor
@Observable
final class SandboxDetailStore {
    private(set) var sandbox: Sandbox?
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    /// Most recent first, as Render returns them.
    private(set) var executions: [SandboxExecution] = []
    private(set) var executionsErrorMessage: String?
    private(set) var hasLoadedExecutions = false

    private(set) var isSaving = false
    /// The execution a stop is in flight for.
    private(set) var stoppingExecutionID: String?
    private(set) var actionResult: SandboxActionResult?

    /// Executions opened from the list, read by ID so one stays on its screen after newer
    /// executions push it out of the bounded recent list.
    private(set) var openedExecutions: [String: SandboxExecution] = [:]
    private(set) var executionErrorMessages: [String: String] = [:]
    /// Bumped by every read of one execution, so a refresh that started before a stop can't
    /// finish after the stop's own read and put back the running state.
    private var executionGenerations: [String: Int] = [:]

    let sandboxID: String
    private let client: RenderClient
    private let ownerID: String
    private let executionLimit: Int
    private let pollInterval: Duration
    private var pollTask: Task<Void, Never>?
    /// False once the screen has gone, so a load or write that finishes afterwards can't start
    /// polling again. The next `load()` turns it back on.
    private var isActive = false
    /// Polls left before giving up on a status that won't settle.
    private var pollsLeft = 0
    /// About 2 minutes at the default interval.
    static let maxPolls = 40
    /// Bumped by every load, so only the newest load's answers are kept. Every write ends with its
    /// own reload, so a load that overlapped the write is always superseded and can't put back the
    /// sandbox from before it.
    private var generation = 0

    init(client: RenderClient, ownerID: String, sandboxID: String, initial: Sandbox? = nil,
         executionLimit: Int = 50, pollInterval: Duration = .seconds(3)) {
        self.client = client
        self.ownerID = ownerID
        self.sandboxID = sandboxID
        self.sandbox = initial
        self.executionLimit = executionLimit
        self.pollInterval = pollInterval
    }

    func load() async {
        isActive = true
        await reload()
        startPollingIfNeeded()
    }

    func stopPolling() {
        isActive = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// The execution as Render reports it now, read by ID. Falls back to the recent list. Stopping
    /// is one-way, so when a later list reload shows it stopped and the read by ID still shows it
    /// running, the list's copy is the newer one and wins.
    func execution(_ id: String) -> SandboxExecution? {
        let listed = executions.first { $0.id == id }
        if let opened = openedExecutions[id], let listed, opened.isRunning, !listed.isRunning { return listed }
        return openedExecutions[id] ?? listed
    }

    /// Reads one execution by ID, for its own screen.
    func loadExecution(_ id: String) async {
        let current = (executionGenerations[id] ?? 0) + 1
        executionGenerations[id] = current
        do {
            let payload = try await client.api
                .retrieveSandboxExecution(path: .init(sandboxId: sandboxID, execId: id), query: .init(ownerId: ownerID))
                .ok.body.json
            guard executionGenerations[id] == current else { return }
            openedExecutions[id] = SandboxExecution(payload)
            executionErrorMessages[id] = nil
        } catch {
            guard !Task.isCancelled, executionGenerations[id] == current else { return }
            executionErrorMessages[id] = message(for: error)
        }
    }

    func dismissActionResult() {
        actionResult = nil
    }

    private func reload() async {
        generation += 1
        let current = generation
        async let details: Void = loadDetails(generation: current)
        async let history: Void = loadExecutions(generation: current)
        _ = await (details, history)
    }

    private func loadDetails(generation current: Int) async {
        do {
            let payload = try await client.api
                .retrieveSandbox(path: .init(sandboxId: sandboxID), query: .init(ownerId: ownerID))
                .ok.body.json
            guard current == generation else { return }
            sandbox = Sandbox(payload.value1)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = message(for: error)
        }
        hasLoaded = true
    }

    private func loadExecutions(generation current: Int) async {
        do {
            let page = try await client.api
                .listSandboxExecutions(path: .init(sandboxId: sandboxID),
                                       query: .init(ownerId: ownerID, limit: executionLimit))
                .ok.body.json
            guard current == generation else { return }
            executions = page.map { SandboxExecution($0.execution) }
            executionsErrorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            executionsErrorMessage = message(for: error)
        }
        hasLoadedExecutions = true
    }

    private func startPollingIfNeeded() {
        guard isActive, pollTask == nil, sandbox?.isTransitional == true else { return }
        pollsLeft = Self.maxPolls
        pollTask = Task { [weak self, pollInterval] in
            while true {
                try? await Task.sleep(for: pollInterval)
                guard let self, !Task.isCancelled else { return }
                await self.reload()
                guard !Task.isCancelled, self.isActive else { return }
                self.pollsLeft -= 1
                if self.sandbox?.isTransitional != true || self.pollsLeft <= 0 {
                    self.pollTask = nil
                    return
                }
            }
        }
    }

    // MARK: - Writes

    /// Suspends the sandbox. Render keeps its memory and disk, and resumes it when a client next
    /// connects. Returns the sandbox as Render reports it afterwards, or nil if the suspend failed.
    @discardableResult
    func suspend() async -> Sandbox? {
        guard !isSaving, sandbox?.canSuspend == true else { return nil }
        let succeeded = await write(success: "Suspending.") {
            _ = try await $0.api.suspendSandbox(path: .init(sandboxId: $1), query: .init(ownerId: $2)).accepted
        }
        return succeeded ? sandbox : nil
    }

    /// Terminates the sandbox. Its memory and disk are gone for good. Returns the sandbox as Render
    /// reports it afterwards, or nil if the terminate failed.
    @discardableResult
    func terminate() async -> Sandbox? {
        guard !isSaving, sandbox?.canTerminate == true else { return nil }
        let succeeded = await write(success: "Terminated.") {
            _ = try await $0.api.terminateSandbox(path: .init(sandboxId: $1), query: .init(ownerId: $2)).noContent
        }
        return succeeded ? sandbox : nil
    }

    /// Stops a running command, leaving the sandbox running. File transfers can't be stopped.
    func stop(_ execution: SandboxExecution) async {
        guard !isSaving, stoppingExecutionID == nil, execution.canStop else { return }
        stoppingExecutionID = execution.id
        defer { stoppingExecutionID = nil }
        actionResult = nil
        do {
            _ = try await client.api.stopSandboxExecution(
                path: .init(sandboxId: sandboxID, execId: execution.id),
                query: .init(ownerId: ownerID)
            ).noContent
            actionResult = SandboxActionResult(message: "Stopped.", isFailure: false)
        } catch {
            actionResult = SandboxActionResult(message: message(for: error), isFailure: true)
        }
        async let list: Void = reload()
        async let detail: Void = loadExecution(execution.id)
        _ = await (list, detail)
    }

    /// Sends a sandbox action, then reloads so the screen shows what Render did. A failure reloads
    /// too, since the sandbox may have changed underneath (terminated elsewhere, timed out).
    private func write(
        success: String,
        _ send: @Sendable (RenderClient, String, String) async throws -> Void
    ) async -> Bool {
        isSaving = true
        actionResult = nil
        var succeeded = true
        do {
            try await send(client, sandboxID, ownerID)
            actionResult = SandboxActionResult(message: success, isFailure: false)
        } catch {
            succeeded = false
            actionResult = SandboxActionResult(message: message(for: error), isFailure: true)
        }
        isSaving = false
        await reload()
        startPollingIfNeeded()
        return succeeded
    }
}

// MARK: - A group

/// One sandbox group: its details, snapshots and builds, with deleting a snapshot or a build.
///
/// The three load together but fail on their own.
@MainActor
@Observable
final class SandboxGroupDetailStore {
    private(set) var group: SandboxGroup?
    private(set) var errorMessage: String?
    private(set) var hasLoaded = false

    /// Newest first.
    private(set) var snapshots: [SandboxSnapshot] = []
    private(set) var snapshotsErrorMessage: String?
    private(set) var hasLoadedSnapshots = false
    private(set) var snapshotsTruncatedAt: Int?

    /// Newest first.
    private(set) var builds: [SandboxBuild] = []
    private(set) var buildsErrorMessage: String?
    private(set) var hasLoadedBuilds = false
    private(set) var buildsTruncatedAt: Int?

    /// The snapshot or build a delete is in flight for.
    private(set) var deletingID: String?
    private(set) var actionResult: SandboxActionResult?

    /// Snapshots and builds opened from the lists, read by ID so a screen shows the artifact as it
    /// is now, such as a build that finished after the group loaded.
    private(set) var openedSnapshots: [String: SandboxSnapshot] = [:]
    private(set) var openedBuilds: [String: SandboxBuild] = [:]
    /// Errors from those reads, keyed by artifact ID.
    private(set) var artifactErrorMessages: [String: String] = [:]
    /// Bumped by every read of one artifact, so only the newest read's answer is kept.
    private var artifactGenerations: [String: Int] = [:]

    let groupID: String
    private let client: RenderClient
    private let ownerID: String
    /// Bumped by every load, so only the newest load's answers are kept.
    private var generation = 0

    init(client: RenderClient, ownerID: String, groupID: String, initial: SandboxGroup? = nil) {
        self.client = client
        self.ownerID = ownerID
        self.groupID = groupID
        self.group = initial
    }

    func load() async {
        generation += 1
        let current = generation
        async let details: Void = loadDetails(generation: current)
        async let snapshots: Void = loadSnapshots(generation: current)
        async let builds: Void = loadBuilds(generation: current)
        _ = await (details, snapshots, builds)
    }

    func dismissActionResult() {
        actionResult = nil
    }

    /// The snapshot as Render last reported it, read by ID. Falls back to the list.
    func snapshot(_ id: String) -> SandboxSnapshot? {
        openedSnapshots[id] ?? snapshots.first { $0.id == id }
    }

    /// The build as Render last reported it, read by ID. Falls back to the list.
    func build(_ id: String) -> SandboxBuild? {
        openedBuilds[id] ?? builds.first { $0.id == id }
    }

    /// Reads one snapshot by ID, for its own screen.
    func loadSnapshot(_ id: String) async {
        let client = client
        let ownerID = ownerID
        let groupID = groupID
        await loadArtifact(id) {
            let payload = try await client.api
                .retrieveSandboxSnapshot(path: .init(sandboxGroupId: groupID, snapshotId: id),
                                         query: .init(ownerId: ownerID))
                .ok.body.json
            return SandboxSnapshot(payload)
        } store: { $0.openedSnapshots[id] = $1 }
    }

    /// Reads one build by ID, for its own screen.
    func loadBuild(_ id: String) async {
        let client = client
        let groupID = groupID
        await loadArtifact(id) {
            let payload = try await client.api
                .retrieveSandboxBuild(path: .init(sandboxGroupId: groupID, buildId: id))
                .ok.body.json
            return SandboxBuild(payload)
        } store: { $0.openedBuilds[id] = $1 }
    }

    private func loadArtifact<Artifact: Sendable>(
        _ id: String,
        fetch: @Sendable () async throws -> Artifact,
        store: (SandboxGroupDetailStore, Artifact) -> Void
    ) async {
        let current = (artifactGenerations[id] ?? 0) + 1
        artifactGenerations[id] = current
        do {
            let artifact = try await fetch()
            guard artifactGenerations[id] == current else { return }
            store(self, artifact)
            artifactErrorMessages[id] = nil
        } catch {
            guard !Task.isCancelled, artifactGenerations[id] == current else { return }
            artifactErrorMessages[id] = message(for: error)
        }
    }

    private func loadDetails(generation current: Int) async {
        do {
            let payload = try await client.api
                .retrieveSandboxGroup(path: .init(sandboxGroupId: groupID))
                .ok.body.json
            guard current == generation else { return }
            group = SandboxGroup(payload)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = message(for: error)
        }
        hasLoaded = true
    }

    private func loadSnapshots(generation current: Int) async {
        let client = client
        let ownerID = ownerID
        let groupID = groupID
        do {
            let paginator = CursorPaginator(pageSize: 100) { cursor, limit in
                try await client.api
                    .listSandboxSnapshots(path: .init(sandboxGroupId: groupID),
                                          query: .init(ownerId: ownerID, cursor: cursor, limit: limit))
                    .ok.body.json
            } unwrap: { envelope in
                (SandboxSnapshot(envelope.snapshot), envelope.cursor)
            }
            let listed = try await paginator.collect(limit: 200)
            guard current == generation else { return }
            snapshots = listed.elements.sorted { $0.requestedAt > $1.requestedAt }
            snapshotsTruncatedAt = listed.truncatedAt
            snapshotsErrorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            snapshotsErrorMessage = message(for: error)
        }
        hasLoadedSnapshots = true
    }

    private func loadBuilds(generation current: Int) async {
        let client = client
        let groupID = groupID
        do {
            let paginator = CursorPaginator(pageSize: 100) { cursor, limit in
                try await client.api
                    .listSandboxBuilds(path: .init(sandboxGroupId: groupID), query: .init(cursor: cursor, limit: limit))
                    .ok.body.json
            } unwrap: { envelope in
                (SandboxBuild(envelope.build), envelope.cursor)
            }
            let listed = try await paginator.collect(limit: 200)
            guard current == generation else { return }
            builds = listed.elements.sorted { $0.createdAt > $1.createdAt }
            buildsTruncatedAt = listed.truncatedAt
            buildsErrorMessage = nil
        } catch {
            guard !Task.isCancelled, current == generation else { return }
            buildsErrorMessage = message(for: error)
        }
        hasLoadedBuilds = true
    }

    /// Deletes a snapshot. Sandboxes already started from it keep running. Returns whether it's
    /// gone.
    @discardableResult
    func delete(_ snapshot: SandboxSnapshot) async -> Bool {
        await delete(id: snapshot.id, name: snapshot.displayName) { client, groupID, ownerID in
            _ = try await client.api.deleteSandboxSnapshot(
                path: .init(sandboxGroupId: groupID, snapshotId: snapshot.id),
                query: .init(ownerId: ownerID)
            ).noContent
        } remove: { $0.snapshots.removeAll { $0.id == snapshot.id } }
    }

    /// Deletes a build. Render refuses while a sandbox still runs it. Returns whether it's gone.
    @discardableResult
    func delete(_ build: SandboxBuild) async -> Bool {
        await delete(id: build.id, name: build.name) { client, groupID, _ in
            _ = try await client.api.deleteSandboxBuild(
                path: .init(sandboxGroupId: groupID, buildId: build.id)
            ).noContent
        } remove: { $0.builds.removeAll { $0.id == build.id } }
    }

    private func delete(
        id: String,
        name: String,
        _ send: @Sendable (RenderClient, String, String) async throws -> Void,
        remove: (SandboxGroupDetailStore) -> Void
    ) async -> Bool {
        guard deletingID == nil else { return false }
        deletingID = id
        defer { deletingID = nil }
        actionResult = nil
        do {
            try await send(client, groupID, ownerID)
        } catch {
            // A 404 means it's already gone: most likely `RetryMiddleware` repeated a DELETE whose
            // first answer was lost, or it was deleted elsewhere. The outcome the user asked for
            // holds, so treat it as success rather than leaving a stale row.
            guard case .notFound = RenderError.wrapping(error) else {
                actionResult = SandboxActionResult(message: message(for: error), isFailure: true)
                return false
            }
        }
        // Render may keep listing it briefly, so an in-flight load is discarded.
        generation += 1
        artifactGenerations[id, default: 0] += 1
        openedSnapshots[id] = nil
        openedBuilds[id] = nil
        remove(self)
        actionResult = SandboxActionResult(message: "Deleted \(name).", isFailure: false)
        return true
    }
}
