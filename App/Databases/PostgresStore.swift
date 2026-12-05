import Foundation
import Observation
import RenderAPI

/// A Postgres instance as the list needs it. Domain projection of `Components.Schemas.Postgres`.
struct PostgresSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let status: Components.Schemas.DatabaseStatus
    let isSuspended: Bool
    let role: Components.Schemas.DatabaseRole
    let isHighAvailabilityEnabled: Bool
    let planDisplayName: String
    let region: Components.Schemas.Region
    let version: String
    let dashboardURL: URL?
    let updatedAt: Date

    init(_ postgres: Components.Schemas.Postgres) {
        self.id = postgres.id
        self.name = postgres.name
        self.status = postgres.status
        self.isSuspended = postgres.suspended == .suspended
        self.role = postgres.role
        self.isHighAvailabilityEnabled = postgres.highAvailabilityEnabled
        self.planDisplayName = datastorePlanDisplayName(postgres.plan.rawValue)
        self.region = postgres.region
        self.version = postgres.version.rawValue
        self.dashboardURL = URL(string: postgres.dashboardUrl)
        self.updatedAt = postgres.updatedAt
    }
}

/// `basic_1gb` → `Basic 1gb`. One helper for every datastore plan spelling, because the generated
/// plan enums are distinct nested types per schema (`Postgres.PlanPayload`, `PostgresDetail.PlanPayload`,
/// `KeyValuePlan`) — a shared enum can't exist, but a shared formatting rule can.
func datastorePlanDisplayName(_ raw: String) -> String {
    raw.replacingOccurrences(of: "_", with: " ").capitalized
}

/// Loads and pages the Postgres list for one owner. Same shape as `ServicesStore`: a page at a
/// time via `CursorPaginator.firstPage`, with search applied client-side over the pages loaded
/// so far.
@MainActor
@Observable
final class PostgresStore {
    private(set) var databases: [PostgresSummary] = []
    private(set) var errorMessage: String?
    private(set) var hasMore = true

    var isLoading: Bool { loads.isLoading }

    var searchText = ""

    private let client: RenderClient
    private let ownerID: String
    private let environmentIDs: [String]?
    private let pageSize: Int
    private var nextCursor: String?
    private var loads = PagedLoads()
    /// Whether ``errorMessage`` came from a refresh rather than a page load. The screen shows it at
    /// the top of the list instead of the bottom, and `retry()` repeats the refresh.
    private(set) var refreshFailed = false

    /// - Parameter environmentIDs: The environments to restrict the list to, or `nil` for the whole
    ///   workspace. A project scope arrives here as the project's environments.
    init(client: RenderClient, ownerID: String, environmentIDs: [String]? = nil, pageSize: Int = 50) {
        self.client = client
        self.ownerID = ownerID
        self.environmentIDs = environmentIDs
        self.pageSize = pageSize
    }

    /// Whether the list is narrowed to a project, which the empty state words differently.
    var isProjectScoped: Bool { environmentIDs != nil }

    /// Databases after the active search text, sorted by name.
    var visibleDatabases: [PostgresSummary] {
        databases
            .filter {
                let query = searchText.trimmingCharacters(in: .whitespaces)
                return query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Reloads the first page. Backs pull-to-refresh and first appearance. The rows on screen stay
    /// until the new page arrives, so a refresh that fails or is cancelled leaves them, and paging
    /// carries on from where it was.
    func refresh() async {
        await refreshFirstPage()
        // A page asked for around the refresh was turned away or dropped; load it now. A cancelled
        // refresh leaves the request for the next one.
        if !Task.isCancelled, loads.takePageWantedAfterRefresh() { await loadNextPage() }
    }

    private func refreshFirstPage() async {
        // A cancelled refresh puts these back, so it leaves the list as it was.
        let earlierError = (errorMessage, refreshFailed)
        errorMessage = nil
        refreshFailed = false
        // Starts before the empty-project return too, so an older page still loading can't
        // append to the emptied list.
        let generation = loads.beginRefresh()
        defer { loads.end(generation) }

        // A project with no environments holds no databases, and an empty `environmentId` filter
        // would be sent as no filter at all — i.e. the entire workspace.
        if let environmentIDs, environmentIDs.isEmpty {
            databases = []
            nextCursor = nil
            hasMore = false
            return
        }

        do {
            let page = try await makePaginator().firstPage()
            guard loads.isCurrent(generation), !Task.isCancelled else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            databases = page.elements
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = true
            // With nothing on screen there's nothing to page from; `retry()` refreshes instead.
            if databases.isEmpty { hasMore = false }
        }
    }

    /// Loads the page after the current cursor. A no-op when a load is in flight or the list is
    /// exhausted, so it's safe to call from an on-appear handler on the last row.
    func loadNextPage() async {
        guard hasMore else { return }
        if let environmentIDs, environmentIDs.isEmpty {
            hasMore = false
            return
        }
        guard let generation = loads.beginPage() else { return }
        defer { loads.end(generation) }

        do {
            let page = try await makePaginator().firstPage(after: nextCursor)
            // A refresh that started meanwhile has replaced the list this page would extend.
            guard loads.isCurrent(generation) else { return }
            databases.append(contentsOf: page.elements)
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = false
            hasMore = false
        }
    }

    /// Tries again after an error: the refresh if that's what failed, otherwise the same page.
    func retry() async {
        if refreshFailed {
            await refresh()
        } else {
            errorMessage = nil
            hasMore = true
            await loadNextPage()
        }
    }

    private func makePaginator() -> CursorPaginator<Components.Schemas.PostgresWithCursor, PostgresSummary> {
        let client = client
        let ownerID = ownerID
        let environmentIDs = environmentIDs
        return CursorPaginator(pageSize: pageSize) { cursor, limit in
            try await client.api
                // Replicas are listed alongside primaries — the row's role badge tells them apart,
                // and hiding them would make a workspace look smaller than its bill.
                .listPostgres(query: .init(
                    ownerId: [ownerID],
                    environmentId: environmentIDs,
                    includeReplicas: true,
                    cursor: cursor,
                    limit: limit
                ))
                .ok.body.json
        } unwrap: { envelope in
            (PostgresSummary(envelope.postgres), envelope.cursor)
        }
    }
}
