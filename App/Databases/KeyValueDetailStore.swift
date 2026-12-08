import Foundation
import Observation
import RenderAPI

/// A Key Value instance as the detail screen needs it: the list projection plus everything only
/// `GET /key-value/{id}` carries. No `dashboardURL` — the detail schema doesn't have one, so the
/// detail *view* carries the list row's copy instead.
struct KeyValueDetailModel: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let status: Components.Schemas.DatabaseStatus
    let planDisplayName: String
    /// The API's plan name, for the Edit sheet's picker.
    let planRawValue: String
    let region: Components.Schemas.Region
    let version: String
    let maxmemoryPolicy: String?
    let persistenceMode: Components.Schemas.PersistenceMode?
    let ipAllowListCount: Int
    let maintenanceScheduledAt: Date?
    let environmentID: String?
    let createdAt: Date
    let updatedAt: Date

    /// The schema has no `suspended` field; the status is the only signal.
    var isSuspended: Bool { status == .suspended }

    init(_ detail: Components.Schemas.KeyValueDetail) {
        self.id = detail.id
        self.name = detail.name
        self.status = detail.status
        self.planDisplayName = datastorePlanDisplayName(detail.plan.rawValue)
        self.planRawValue = detail.plan.rawValue
        self.region = detail.region
        self.version = detail.version
        self.maxmemoryPolicy = detail.options.maxmemoryPolicy
        self.persistenceMode = detail.options.persistenceMode
        self.ipAllowListCount = detail.ipAllowList?.count ?? 0
        self.maintenanceScheduledAt = detail.maintenance?.scheduledAt
        self.environmentID = detail.environmentId
        self.createdAt = detail.createdAt
        self.updatedAt = detail.updatedAt
    }
}

/// Connection details from `GET /key-value/{id}/connection-info`. Every field is a secret.
struct KeyValueConnectionModel: Hashable, Sendable {
    let internalConnectionString: String
    let externalConnectionString: String
    let cliCommand: String

    init(_ info: Components.Schemas.KeyValueConnectionInfo) {
        self.internalConnectionString = info.internalConnectionString
        self.externalConnectionString = info.externalConnectionString
        self.cliCommand = info.cliCommand
    }
}

/// Backs the Key Value detail screen. Same shape as `PostgresDetailStore`, with the smaller action
/// set the API offers.
@MainActor
@Observable
final class KeyValueDetailStore {
    private(set) var instance: KeyValueDetailModel?
    private(set) var connection: KeyValueConnectionModel?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// Set when the connection-info call failed while the instance itself loaded — the connection
    /// section then says so rather than blanking the whole screen.
    private(set) var connectionErrorMessage: String?
    /// Set while an action's request is in flight, to disable the menu and show which one is running.
    private(set) var actionInFlight: KeyValueAction?
    /// Outcome banner for the last action — success or failure.
    private(set) var actionResult: ActionResult?
    /// Set while an edit or a delete is in flight. Separate from `actionInFlight`, which names the
    /// lifecycle action running, but both keep the other from starting.
    private(set) var isSaving = false
    /// Set once Render has deleted the instance, so the screen closes and nothing reloads it.
    private(set) var isDeleted = false

    struct ActionResult: Identifiable, ActionOutcome {
        let id = UUID()
        let message: String
        let isFailure: Bool
    }

    private let client: RenderClient
    let keyValueID: String
    /// Interval between polls while the status is transitional.
    private let pollInterval: Duration
    private var pollTask: Task<Void, Never>?
    /// Whether the screen is still checking for changes. Tests wait on this to know polling is done.
    var isPolling: Bool { pollTask != nil }
    /// Polls left in the window after a save. Render answers the PATCH before it starts the
    /// restart or update a change causes (seen live: `available` on the reload right after a save,
    /// `config_restart` moments later), so a save keeps checking briefly even while the status
    /// still looks settled.
    private var settlePollsLeft = 0
    /// How many polls the window after a save allows — about 30 seconds at the default interval.
    static let settlePolls = 5
    /// Whether this round of polling has seen a restart or update. Render can report
    /// `unavailable` for a moment as one finishes (seen live after a Key Value restart), so after
    /// one the screen keeps checking until it's `available` again, for up to `recoveryPolls`.
    private var sawChange = false
    /// How long the screen waits for `available` after a change — about 2 minutes at the default
    /// interval, so a real outage still stops the polling.
    static let recoveryPolls = 20

    init(client: RenderClient, keyValueID: String, pollInterval: Duration = .seconds(6)) {
        self.client = client
        self.keyValueID = keyValueID
        self.pollInterval = pollInterval
    }

    /// Actions offered for the current instance. Empty until the detail loads.
    var availableActions: [KeyValueAction] {
        guard let instance else { return [] }
        return [instance.isSuspended ? .resume : .suspend]
    }

    /// Loads the instance and its connection info together, then resumes polling if mid-transition.
    func load() async {
        guard !isDeleted else { return }
        isLoading = instance == nil
        defer { isLoading = false }
        await reload()
        startPollingIfNeeded()
    }

    /// Pull-to-refresh: same fetch, but never shows the full-screen spinner.
    func refresh() async {
        guard !isDeleted else { return }
        await reload()
        startPollingIfNeeded()
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        settlePollsLeft = 0
        sawChange = false
    }

    func dismissActionResult() {
        actionResult = nil
    }

    /// Runs an action, then reloads so the UI reflects what Render actually did.
    func perform(_ action: KeyValueAction) async {
        guard actionInFlight == nil, !isSaving, !isDeleted else { return }
        actionInFlight = action
        actionResult = nil
        defer { actionInFlight = nil }

        do {
            try await send(action)
            actionResult = ActionResult(message: action.successMessage, isFailure: false)
        } catch {
            let message = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
            actionResult = ActionResult(message: message, isFailure: true)
        }
        await reload()
        startPollingIfNeeded()
    }

    // MARK: - Editing and deleting

    /// Saves the Edit sheet's changes, sending only the fields that changed.
    /// - Returns: `nil` once saved, or the message to show in the sheet, which stays open so the
    ///   edits aren't lost.
    func save(_ edit: KeyValueEdit) async -> String? {
        guard actionInFlight == nil, !isSaving, !isDeleted else { return "Another change is still running." }
        if let problem = edit.problem { return problem }
        guard let body = edit.requestBody else { return nil }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            _ = try await client.api.updateKeyValue(
                path: .init(redisId: keyValueID),
                body: .json(body)
            ).ok
        } catch {
            // Render can apply part of a rejected PATCH (seen live for Postgres), so reload to show
            // what it actually kept, and watch any change that part started.
            await reload()
            settlePollsLeft = Self.settlePolls
            startPollingIfNeeded()
            return RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        actionResult = ActionResult(message: "Saved.", isFailure: false)
        // A plan change can leave the instance mid-transition, so this may start polling.
        await reload()
        settlePollsLeft = Self.settlePolls
        startPollingIfNeeded()
        return nil
    }

    /// Deletes the instance. One that's already gone counts as deleted.
    /// - Returns: True once the instance is gone.
    func delete() async -> Bool {
        guard actionInFlight == nil, !isSaving, !isDeleted else { return false }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            try await client.api.deleteKeyValue(path: .init(redisId: keyValueID)).expectSuccess()
        } catch {
            guard case .notFound = RenderError.wrapping(error) else {
                actionResult = ActionResult(
                    message: RenderError.wrapping(error).errorDescription ?? "Something went wrong.",
                    isFailure: true
                )
                return false
            }
        }
        isDeleted = true
        stopPolling()
        return true
    }

    // MARK: - API calls

    /// The one place a `KeyValueAction` becomes an API call. Both endpoints answer 202. The path
    /// parameter is spelled `redisId` — a legacy of the endpoints' `/redis` ancestry.
    private func send(_ action: KeyValueAction) async throws {
        switch action {
        case .suspend:
            _ = try await client.api.suspendKeyValue(path: .init(redisId: keyValueID)).accepted
        case .resume:
            _ = try await client.api.resumeKeyValue(path: .init(redisId: keyValueID)).accepted
        }
    }

    private func reload() async {
        let client = client
        let keyValueID = keyValueID
        // Independent calls, so overlap them. The connection leg reports its own failure instead
        // of throwing: losing credentials display shouldn't blank a screen whose instance loaded.
        async let connectionAttempt: Result<KeyValueConnectionModel, any Error> = {
            do {
                let info = try await client.api
                    .retrieveKeyValueConnectionInfo(path: .init(redisId: keyValueID))
                    .ok.body.json
                return .success(KeyValueConnectionModel(info))
            } catch {
                return .failure(error)
            }
        }()

        do {
            let detail = try await client.api
                .retrieveKeyValue(path: .init(redisId: keyValueID))
                .ok.body.json
            // A delete that finished while this was loading: its 404 or stale copy means nothing.
            guard !isDeleted else { return }
            self.instance = KeyValueDetailModel(detail)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, !isDeleted else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
        }

        let connectionResult = await connectionAttempt
        guard !Task.isCancelled, !isDeleted else { return }
        switch connectionResult {
        case .success(let connection):
            self.connection = connection
            connectionErrorMessage = nil
        case .failure(let error):
            connection = nil
            connectionErrorMessage = RenderError.wrapping(error).errorDescription
        }
    }

    private var needsPolling: Bool {
        instance?.status.isTransitional == true || settlePollsLeft > 0
    }

    /// Polls while the status is still moving or a save's window is open, and stops as soon as both
    /// are done — so an idle instance costs no requests at all.
    private func startPollingIfNeeded() {
        // A change the last load already shows (the screen opened mid-restart, or the save's reload
        // caught it) counts as seen, so it gets the same recovery window as one a poll finds.
        if instance?.status.isTransitional == true {
            sawChange = true
            settlePollsLeft = Self.recoveryPolls
        }
        guard needsPolling, !isDeleted else {
            stopPolling()
            return
        }
        guard pollTask == nil else { return }

        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.reload()
                // Left the screen during the reload: stopPolling already reset the state.
                guard !Task.isCancelled else { return }
                // While a change runs, keep the window open; once it ends, stop at `available` and
                // give anything else (a brief `unavailable`) the window to clear.
                let status = self.instance?.status
                if status?.isTransitional == true {
                    self.sawChange = true
                    self.settlePollsLeft = Self.recoveryPolls
                } else if self.sawChange, status == .available {
                    self.settlePollsLeft = 0
                } else if self.settlePollsLeft > 0 {
                    self.settlePollsLeft -= 1
                }
                if !self.needsPolling {
                    self.pollTask = nil
                    self.sawChange = false
                    return
                }
            }
        }
    }
}
