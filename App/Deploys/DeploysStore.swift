import Foundation
import Observation
import RenderAPI

/// Loads and pages one service's deploy history.
///
/// Same shape as `ServicesStore`: a page at a time via `CursorPaginator.firstPage`, appended as the
/// user scrolls.
@MainActor
@Observable
final class DeploysStore {
    private(set) var deploys: [DeploySummary] = []
    private(set) var errorMessage: String?
    private(set) var hasMore = true

    var isLoading: Bool { loads.isLoading }

    private let client: RenderClient
    private let serviceID: String
    private let pageSize: Int
    private var nextCursor: String?
    private var loads = PagedLoads()
    /// Whether ``errorMessage`` came from a refresh rather than a page load. The screen shows it at
    /// the top of the list instead of the bottom, and `retry()` repeats the refresh.
    private(set) var refreshFailed = false

    init(client: RenderClient, serviceID: String, pageSize: Int = 20) {
        self.client = client
        self.serviceID = serviceID
        self.pageSize = pageSize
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
        let generation = loads.beginRefresh()
        defer { loads.end(generation) }

        do {
            let page = try await Self.paginator(client: client, serviceID: serviceID, pageSize: pageSize).firstPage()
            guard loads.isCurrent(generation), !Task.isCancelled else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            deploys = page.elements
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
            if deploys.isEmpty { hasMore = false }
        }
    }

    /// Loads the page after the current cursor. A no-op when a load is in flight or the list is
    /// exhausted, so it's safe to call from an on-appear handler on the last row.
    func loadNextPage() async {
        guard hasMore else { return }
        guard let generation = loads.beginPage() else { return }
        defer { loads.end(generation) }

        do {
            let page = try await Self.paginator(client: client, serviceID: serviceID, pageSize: pageSize).firstPage(after: nextCursor)
            // A refresh that started meanwhile has replaced the list this page would extend.
            guard loads.isCurrent(generation) else { return }
            deploys.append(contentsOf: page.elements)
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

    /// One envelope's worth of deploy history, with the spec's optionality resolved.
    ///
    /// `deployWithCursor` marks both members optional even though the API always sends both;
    /// an envelope missing either is dropped, which at worst ends paging a page early.
    struct Envelope: Sendable {
        let deploy: Components.Schemas.Deploy
        let cursor: String
    }

    static func paginator(
        client: RenderClient,
        serviceID: String,
        pageSize: Int
    ) -> CursorPaginator<Envelope, DeploySummary> {
        CursorPaginator(pageSize: pageSize) { cursor, limit in
            try await client.api
                .listDeploys(
                    path: .init(serviceId: serviceID),
                    query: .init(cursor: cursor, limit: limit)
                )
                .ok.body.json
                .compactMap { envelope in
                    guard let deploy = envelope.deploy, let cursor = envelope.cursor else { return nil }
                    return Envelope(deploy: deploy, cursor: cursor)
                }
        } unwrap: { envelope in
            (DeploySummary(envelope.deploy), envelope.cursor)
        }
    }

    /// The newest deploy, or `nil` when the service has never deployed. Used by the detail screen,
    /// which needs current status without the whole history.
    static func latestDeploy(client: RenderClient, serviceID: String) async throws -> DeploySummary? {
        try await paginator(client: client, serviceID: serviceID, pageSize: 1)
            .firstPage()
            .elements
            .first
    }

    /// Starts a deploy of the service's latest commit or image.
    ///
    /// Lives here rather than on a screen's store because two screens start deploys: the detail
    /// screen's action menu, and the config screens' success banner — where a deploy is what makes a
    /// just-saved variable actually live.
    ///
    /// The only operation with two documented success codes: 201 when Render created a deploy, 202
    /// when it accepted the request but had nothing new to build. Both are successes.
    static func createDeploy(client: RenderClient, serviceID: String, clearCache: Bool) async throws {
        let output = try await client.api.createDeploy(
            path: .init(serviceId: serviceID),
            body: .json(.init(clearCache: clearCache ? .clear : .doNotClear))
        )
        switch output {
        case .created, .accepted:
            break
        case .undocumented(let statusCode, _):
            throw RenderError.from(statusCode: statusCode, message: nil)
        default:
            // Unreachable: StatusMappingMiddleware turns every documented 4xx/5xx into a thrown
            // RenderError before the client ever builds an `Output`. Failing loudly rather than
            // silently reporting success keeps that true if the middleware stack changes.
            throw RenderError.server(statusCode: 500, message: "Render rejected the deploy request.")
        }
    }
}
