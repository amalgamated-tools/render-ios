import Foundation
import Observation
import RenderAPI

/// A Postgres instance as the detail screen needs it: the list projection plus everything only
/// `GET /postgres/{id}` carries.
struct PostgresDetailModel: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let status: Components.Schemas.DatabaseStatus
    let isSuspended: Bool
    let suspenders: [Components.Schemas.SuspenderType]
    let role: Components.Schemas.DatabaseRole
    let isHighAvailabilityEnabled: Bool
    let planDisplayName: String
    /// The plan as Render names it, which the Edit sheet maps to its plan choices.
    let planRawValue: String
    let region: Components.Schemas.Region
    let version: String
    let diskSizeGB: Int?
    let isDiskAutoscalingEnabled: Bool
    let databaseName: String
    let databaseUser: String
    let primaryPostgresID: String?
    let readReplicaNames: [String]
    let ipAllowListCount: Int
    let maintenanceScheduledAt: Date?
    let environmentID: String?
    let dashboardURL: URL?
    let createdAt: Date
    let updatedAt: Date
    let expiresAt: Date?

    init(_ detail: Components.Schemas.PostgresDetail) {
        self.id = detail.id
        self.name = detail.name
        self.status = detail.status
        self.isSuspended = detail.suspended == .suspended
        self.suspenders = detail.suspenders
        self.role = detail.role
        self.isHighAvailabilityEnabled = detail.highAvailabilityEnabled
        self.planDisplayName = datastorePlanDisplayName(detail.plan.rawValue)
        self.planRawValue = detail.plan.rawValue
        self.region = detail.region
        self.version = detail.version.rawValue
        self.diskSizeGB = detail.diskSizeGB
        self.isDiskAutoscalingEnabled = detail.diskAutoscalingEnabled
        self.databaseName = detail.databaseName
        self.databaseUser = detail.databaseUser
        self.primaryPostgresID = detail.primaryPostgresID
        self.readReplicaNames = detail.readReplicas.map(\.name)
        self.ipAllowListCount = detail.ipAllowList?.count ?? 0
        self.maintenanceScheduledAt = detail.maintenance?.scheduledAt
        self.environmentID = detail.environmentId
        self.dashboardURL = URL(string: detail.dashboardUrl)
        self.createdAt = detail.createdAt
        self.updatedAt = detail.updatedAt
        self.expiresAt = detail.expiresAt
    }
}

/// Connection credentials from `GET /postgres/{id}/connection-info`. Every field is a secret.
struct PostgresConnectionModel: Hashable, Sendable {
    let password: String
    let internalConnectionString: String
    let externalConnectionString: String
    let internalConnectionPoolString: String?
    let externalConnectionPoolString: String?
    let psqlCommand: String

    init(_ info: Components.Schemas.PostgresConnectionInfo) {
        self.password = info.password
        self.internalConnectionString = info.internalConnectionString
        self.externalConnectionString = info.externalConnectionString
        self.internalConnectionPoolString = info.internalConnectionPoolString
        self.externalConnectionPoolString = info.externalConnectionPoolString
        self.psqlCommand = info.psqlCommand
    }
}

/// Backs the Postgres detail screen: the database itself, its connection info, and the lifecycle
/// actions.
///
/// Every action follows the `ServiceDetailStore` path — call, show the outcome in a banner, then
/// reload, because these endpoints are asynchronous and the local copy is stale the moment they
/// return. While the status is transitional the store polls until it settles.
@MainActor
@Observable
final class PostgresDetailStore {
    private(set) var database: PostgresDetailModel?
    private(set) var connection: PostgresConnectionModel?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// Set when the connection-info call failed while the database itself loaded — the connection
    /// section then says so rather than blanking the whole screen.
    private(set) var connectionErrorMessage: String?
    /// Set while an action's request is in flight, to disable the menu and show which one is running.
    private(set) var actionInFlight: PostgresAction?
    /// Outcome banner for the last action — success or failure.
    private(set) var actionResult: ActionResult?
    /// Set while an edit or a delete is in flight. Separate from `actionInFlight`, which names the
    /// lifecycle action running, but both keep the other from starting.
    private(set) var isSaving = false
    /// Set once Render has deleted the database, so the screen closes and nothing reloads it.
    private(set) var isDeleted = false

    struct ActionResult: Identifiable, ActionOutcome {
        let id = UUID()
        let message: String
        let isFailure: Bool
    }

    private let client: RenderClient
    let postgresID: String
    /// Interval between polls while the status is transitional — a restart or failover takes a
    /// while, so this is a compromise between looking live and burning the rate limit.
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

    init(client: RenderClient, postgresID: String, pollInterval: Duration = .seconds(6)) {
        self.client = client
        self.postgresID = postgresID
        self.pollInterval = pollInterval
    }

    /// Actions offered for the current database, in menu order. Empty until the detail loads,
    /// since availability depends on role, HA, and suspended state.
    var availableActions: [PostgresAction] {
        guard let database else { return [] }
        var actions: [PostgresAction] = []
        if !database.isSuspended {
            actions.append(.restart)
        }
        // Failover promotes the standby, so it needs one to exist (HA on), a primary to promote
        // *from*, and a database that is actually serving.
        if database.isHighAvailabilityEnabled, database.role == .primary, database.status == .available {
            actions.append(.failover)
        }
        actions.append(database.isSuspended ? .resume : .suspend)
        return actions
    }

    /// Loads the database and its connection info together, then resumes polling if mid-transition.
    func load() async {
        guard !isDeleted else { return }
        isLoading = database == nil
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
    func perform(_ action: PostgresAction) async {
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
    func save(_ edit: PostgresEdit) async -> String? {
        guard actionInFlight == nil, !isSaving, !isDeleted else { return "Another change is still running." }
        if let problem = edit.problem { return problem }
        guard let body = edit.requestBody else { return nil }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            _ = try await client.api.updatePostgres(
                path: .init(postgresId: postgresID),
                body: .json(body)
            ).ok
        } catch {
            // Render can apply part of a rejected PATCH (a rename went through while a bad disk
            // size was refused, seen live), so reload to show what it actually kept.
            await reload()
            // A part Render did apply may have started a change worth watching.
            settlePollsLeft = Self.settlePolls
            startPollingIfNeeded()
            return RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        actionResult = ActionResult(message: "Saved.", isFailure: false)
        // A plan or disk change can leave the database mid-transition, so this may start polling.
        await reload()
        settlePollsLeft = Self.settlePolls
        startPollingIfNeeded()
        return nil
    }

    /// Deletes the database. One that's already gone counts as deleted.
    /// - Returns: True once the database is gone.
    func delete() async -> Bool {
        guard actionInFlight == nil, !isSaving, !isDeleted else { return false }
        isSaving = true
        actionResult = nil
        defer { isSaving = false }
        do {
            try await client.api.deletePostgres(path: .init(postgresId: postgresID)).expectSuccess()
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

    /// The one place a `PostgresAction` becomes an API call. All four endpoints answer 202;
    /// `StatusMappingMiddleware` has already turned any terminal 4xx/5xx into a thrown
    /// `RenderError`, so reaching `.accepted` is the whole check.
    private func send(_ action: PostgresAction) async throws {
        switch action {
        case .restart:
            _ = try await client.api.restartPostgres(path: .init(postgresId: postgresID)).accepted
        case .failover:
            _ = try await client.api.failoverPostgres(path: .init(postgresId: postgresID)).accepted
        case .suspend:
            _ = try await client.api.suspendPostgres(path: .init(postgresId: postgresID)).accepted
        case .resume:
            _ = try await client.api.resumePostgres(path: .init(postgresId: postgresID)).accepted
        }
    }

    private func reload() async {
        let client = client
        let postgresID = postgresID
        // Independent calls, so overlap them. The connection leg reports its own failure instead
        // of throwing: losing credentials display shouldn't blank a screen whose database loaded.
        async let connectionAttempt: Result<PostgresConnectionModel, any Error> = {
            do {
                let info = try await client.api
                    .retrievePostgresConnectionInfo(path: .init(postgresId: postgresID))
                    .ok.body.json
                return .success(PostgresConnectionModel(info))
            } catch {
                return .failure(error)
            }
        }()

        do {
            let detail = try await client.api
                .retrievePostgres(path: .init(postgresId: postgresID))
                .ok.body.json
            // A delete that finished while this was loading: its 404 or stale copy means nothing.
            guard !isDeleted else { return }
            self.database = PostgresDetailModel(detail)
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
        database?.status.isTransitional == true || settlePollsLeft > 0
    }

    /// Polls while the status is still moving or a save's window is open, and stops as soon as both
    /// are done — so an idle database costs no requests at all.
    private func startPollingIfNeeded() {
        // A change the last load already shows (the screen opened mid-restart, or the save's reload
        // caught it) counts as seen, so it gets the same recovery window as one a poll finds.
        if database?.status.isTransitional == true {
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
                let status = self.database?.status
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
