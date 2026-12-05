import Foundation
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// A load cancelled mid-request (the screen closed, or SwiftUI restarted its task) isn't a failure:
/// it shows no error and leaves what's on screen alone. One store per way a load handles errors.
@MainActor
@Suite("Cancelled loads")
struct CancelledLoadTests {
    @Test("a cancelled page shows no error and leaves the list able to load more")
    func pagedList() async throws {
        let (client, transport) = stallingClient("/services", body: "{}")
        let store = ServicesStore(client: client, ownerID: Fixtures.ownerID)

        try await cancel({ await store.loadNextPage() }, at: "/services", on: transport)

        #expect(store.errorMessage == nil)
        #expect(store.hasMore, "a cancelled page mustn't end the list")
    }

    @Test("cancelled workspace and member requests show no error")
    func resultsGatheredFromTwoRequests() async throws {
        let (client, transport) = stallingClient("/owners", body: "{}")
        let store = WorkspaceMembersStore(client: client, ownerID: "tea-1")

        try await cancel({ await store.load() }, at: "/owners/tea-1/members", on: transport)

        #expect(store.errorMessage == nil)
        #expect(store.membersErrorMessage == nil)
        #expect(!store.hasLoaded)
    }

    @Test("a cancelled metrics refresh keeps the charts instead of blanking them behind an error")
    func metricsRefresh() async throws {
        let stalled = StalledPaths()
        let (client, transport) = stallingClient(stalled) { _ in (200, Fixtures.metricSeries(unit: "%")) }
        let store = MetricsStore(client: client, resourceID: "srv-1", charts: [MetricsCatalog.cpu])
        await store.load()
        let loaded = store.seriesByKind
        #expect(!loaded.isEmpty)

        stalled.stall("/metrics")
        try await cancel({ await store.load() }, at: "/metrics", on: transport)

        #expect(store.seriesByKind == loaded)
        #expect(store.failedKindIDs.isEmpty)
        #expect(store.errorMessage == nil)
    }

    @Test("a workspace override list cancelled during its service-name lookups saves nothing")
    func overrideNameLookups() async throws {
        let list = #"[{"cursor":"c1","override":{"serviceId":"srv-1","notificationsToSend":"all","previewNotificationsEnabled":"default"}}]"#
        let (client, transport) = stallingClient(StalledPaths(["/services/"])) { _ in (200, list) }
        let store = NotificationSettingsStore(client: client, ownerID: "tea-1")

        try await cancel({ await store.loadOverrides() }, at: "/services/srv-1", on: transport)

        #expect(store.overriddenServices == nil, "a cancelled lookup would list the service by its ID")
        #expect(store.overridesErrorMessage == nil)
    }

    @Test("a cancelled first backups load isn't marked loaded, so the screen doesn't say there are no exports")
    func backupsFirstLoad() async throws {
        let (client, transport) = stallingClient(StalledPaths(["/postgres/dpg-1/export"])) { _ in
            (200, #"{"recoveryStatus":"AVAILABLE","startsAt":"2026-11-14T04:00:00Z"}"#)
        }
        let store = PostgresBackupsStore(client: client, postgresID: "dpg-1")

        try await cancel({ await store.load() }, at: "/postgres/dpg-1/export", on: transport)

        #expect(!store.hasLoaded)
        #expect(store.exportsErrorMessage == nil)
    }
}
