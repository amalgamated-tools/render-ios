import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// A paged list's refresh keeps the rows on screen until its first page arrives (#106). One case per
/// store; each loads one row with more to come, then refreshes into a cancel or a failure.
@MainActor
@Suite("Refreshing keeps the rows")
struct RefreshKeepsRowsTests {
    /// One store, seen through what these tests need.
    struct Subject {
        let refresh: @MainActor () async -> Void
        let loadNextPage: @MainActor () async -> Void
        let rowIDs: @MainActor () -> [String]
        let errorMessage: @MainActor () -> String?
        let refreshFailed: @MainActor () -> Bool
        let hasMore: @MainActor () -> Bool
        let retry: @MainActor () async -> Void
    }

    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        /// The first page's body, then the next page's. Each holds one row.
        let firstPage: String
        let nextPage: String
        /// Whether a request is for the next page rather than the first.
        let isNextPage: @Sendable (String) -> Bool
        let make: @MainActor @Sendable (RenderClient) -> Subject

        var testDescription: String { name }
    }

    nonisolated static let cases: [Case] = [
        Case(
            name: "services",
            firstPage: Fixtures.servicesPage([(id: "srv-1", name: "api")]),
            nextPage: Fixtures.servicesPage([(id: "srv-2", name: "worker")]),
            isNextPage: { $0.contains("cursor=") },
            make: { client in
                let store = ServicesStore(client: client, ownerID: Fixtures.ownerID, pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.services.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "Postgres databases",
            firstPage: Fixtures.postgresPage([(id: "dpg-1", name: "main")]),
            nextPage: Fixtures.postgresPage([(id: "dpg-2", name: "replica")]),
            isNextPage: { $0.contains("cursor=") },
            make: { client in
                let store = PostgresStore(client: client, ownerID: Fixtures.ownerID, pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.databases.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "Key Value instances",
            firstPage: Fixtures.keyValuePage([(id: "red-1", name: "cache")]),
            nextPage: Fixtures.keyValuePage([(id: "red-2", name: "queue")]),
            isNextPage: { $0.contains("cursor=") },
            make: { client in
                let store = KeyValueStore(client: client, ownerID: Fixtures.ownerID, pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.instances.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "deploys",
            firstPage: Fixtures.deploysPage([(id: "dep-2", status: "live")]),
            nextPage: Fixtures.deploysPage([(id: "dep-1", status: "deactivated")]),
            isNextPage: { $0.contains("cursor=") },
            make: { client in
                let store = DeploysStore(client: client, serviceID: "srv-1", pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.deploys.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "service events",
            firstPage: Fixtures.eventsPage([(id: "evt-2", type: "deploy_ended", timestamp: "2026-08-12T10:00:00Z")]),
            nextPage: Fixtures.eventsPage([(id: "evt-1", type: "deploy_started", timestamp: "2026-08-12T09:00:00Z")]),
            isNextPage: { $0.contains("endTime=") },
            make: { client in
                let store = ServiceEventsStore(client: client, serviceID: "srv-1", pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.events.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "jobs",
            firstPage: jobsPage("job-2"),
            nextPage: jobsPage("job-1"),
            isNextPage: { $0.contains("cursor=") },
            make: { client in
                let store = JobsStore(client: client, serviceID: "srv-1", pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.jobs.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
        Case(
            name: "logs",
            firstPage: Fixtures.logsPage([(id: "log-2", message: "listening")], hasMore: true),
            nextPage: Fixtures.logsPage([(id: "log-1", message: "starting")], hasMore: false),
            isNextPage: { $0.contains("startTime=") },
            make: { client in
                let store = LogsStore(client: client, ownerID: Fixtures.ownerID, resourceIDs: ["srv-1"], pageSize: 1)
                return Subject(
                    refresh: store.refresh, loadNextPage: store.loadNextPage,
                    rowIDs: { store.lines.map(\.id) }, errorMessage: { store.errorMessage },
                    refreshFailed: { store.refreshFailed }, hasMore: { store.hasMore },
                    retry: store.retry
                )
            }
        ),
    ]

    /// A settled job, so the jobs store doesn't start polling.
    private nonisolated static func jobsPage(_ id: String) -> String {
        #"[{"job":{"id":"\#(id)","serviceId":"srv-1","startCommand":"true","planId":"plan-1","status":"succeeded","createdAt":"2026-11-14T10:00:00Z"},"cursor":"c-\#(id)"}]"#
    }

    /// A store that has loaded its first page, with a client whose requests can be held or failed.
    private func loaded(
        _ testCase: Case,
        holdingNextPageAt gate: LoadGate? = nil,
        holdingFirstPageAt firstPageGate: LoadGate? = nil,
        while holdingFirstPage: FailSwitch? = nil
    ) async -> (Subject, StalledPaths, FailSwitch, StubTransport) {
        let stalled = StalledPaths()
        let failing = FailSwitch()
        let transport = StubTransport { request, _, _ in
            let path = request.path ?? ""
            if stalled.matches(path) { try await Task.sleep(for: .seconds(30)) }
            if testCase.isNextPage(path), let gate { await gate.hold() }
            if !testCase.isNextPage(path), holdingFirstPage?.isOn == true, let firstPageGate {
                await firstPageGate.hold()
            }
            var response = HTTPResponse(status: failing.isOn ? .internalServerError : .ok)
            response.headerFields = [.contentType: "application/json"]
            let body = failing.isOn
                ? #"{"message":"Render is having a moment"}"#
                : (testCase.isNextPage(path) ? testCase.nextPage : testCase.firstPage)
            return (response, HTTPBody(body))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let subject = testCase.make(client)
        await subject.refresh()
        return (subject, stalled, failing, transport)
    }

    @Test("a cancelled refresh leaves the rows, shows no error, and paging carries on", arguments: cases)
    func cancelledRefresh(_ testCase: Case) async throws {
        let (subject, stalled, _, transport) = await loaded(testCase)
        let firstIDs = subject.rowIDs()
        #expect(firstIDs.count == 1)
        #expect(subject.hasMore())

        stalled.stall("/")
        try await cancel({ await subject.refresh() }, at: "/", on: transport)

        #expect(subject.rowIDs() == firstIDs)
        #expect(subject.errorMessage() == nil)
        #expect(subject.hasMore())

        stalled.releaseAll()
        await subject.loadNextPage()
        #expect(subject.rowIDs().count == 2, "the next page should follow the rows that were kept")
        #expect(subject.rowIDs().first == firstIDs.first)
        #expect(testCase.isNextPage(transport.requests.last?.path ?? ""), "paging should resume from where it was")
    }

    @Test("a failed refresh leaves the rows and shows its error as a refresh error", arguments: cases)
    func failedRefresh(_ testCase: Case) async throws {
        let (subject, _, failing, _) = await loaded(testCase)
        let firstIDs = subject.rowIDs()

        failing.isOn = true
        await subject.refresh()

        #expect(subject.rowIDs() == firstIDs)
        #expect(subject.errorMessage() != nil)
        #expect(subject.refreshFailed())

        failing.isOn = false
        await subject.refresh()
        #expect(subject.errorMessage() == nil)
        #expect(!subject.refreshFailed())
    }

    @Test("a cancelled refresh after a failed page leaves that page's error, and its retry still pages", arguments: cases)
    func cancelledRefreshKeepsPageError(_ testCase: Case) async throws {
        let (subject, stalled, failing, transport) = await loaded(testCase)
        let firstIDs = subject.rowIDs()
        failing.isOn = true
        await subject.loadNextPage()
        let pageError = try #require(subject.errorMessage())
        #expect(!subject.hasMore())

        failing.isOn = false
        stalled.stall("/")
        try await cancel({ await subject.refresh() }, at: "/", on: transport)

        // Without the error row there'd be no way to page: `hasMore` is still false.
        #expect(subject.rowIDs() == firstIDs)
        #expect(subject.errorMessage() == pageError)
        #expect(!subject.refreshFailed())

        stalled.releaseAll()
        await subject.retry()
        #expect(subject.rowIDs().count == 2)
        #expect(testCase.isNextPage(transport.requests.last?.path ?? ""), "the retry should load the failed page")
    }

    @Test("after a failed refresh the next page still loads, and its own failure becomes a page error", arguments: cases)
    func pagingAfterFailedRefresh(_ testCase: Case) async throws {
        let (subject, _, failing, transport) = await loaded(testCase)
        failing.isOn = true
        await subject.refresh()
        #expect(subject.refreshFailed())
        // The screen shows the paging footer while there's more, so scrolling down pages from here.
        #expect(subject.hasMore())

        await subject.loadNextPage()
        #expect(subject.errorMessage() != nil)
        #expect(!subject.refreshFailed(), "a failed page should be retried as a page, not as the refresh")

        failing.isOn = false
        await subject.retry()
        #expect(subject.rowIDs().count == 2)
        #expect(testCase.isNextPage(transport.requests.last?.path ?? ""))
    }

    @Test("a page asked for while a refresh is loading loads once the refresh lands", arguments: cases)
    func pageAskedForDuringRefresh(_ testCase: Case) async throws {
        let gate = LoadGate()
        let holding = FailSwitch()
        let (subject, _, _, transport) = await loaded(testCase, holdingFirstPageAt: gate, while: holding)
        let firstIDs = subject.rowIDs()

        holding.isOn = true
        let refreshing = Task { await subject.refresh() }
        await gate.waitUntilEntered(count: 1)
        holding.isOn = false
        // The rows stay through the refresh, so the paging footer that comes into view now stays
        // mounted and this is the only time it asks.
        await subject.loadNextPage()
        #expect(subject.rowIDs() == firstIDs)
        await gate.open()
        await refreshing.value

        #expect(subject.rowIDs().count == 2, "the page asked for during the refresh was never loaded")
        #expect(subject.rowIDs().first == firstIDs.first)
        #expect(testCase.isNextPage(transport.requests.last?.path ?? ""))
    }

    @Test("a refresh while a page is loading goes ahead, drops that page, and loads it again after", arguments: cases)
    func pageDuringRefresh(_ testCase: Case) async throws {
        let gate = LoadGate()
        let (subject, _, _, transport) = await loaded(testCase, holdingNextPageAt: gate)
        let firstIDs = subject.rowIDs()
        func firstPagesSent() -> Int { transport.requests.filter { !testCase.isNextPage($0.path ?? "") }.count }

        let paging = Task { await subject.loadNextPage() }
        await gate.waitUntilEntered(count: 1)
        let before = firstPagesSent()
        let refreshing = Task { await subject.refresh() }
        while firstPagesSent() == before { try await Task.sleep(for: .milliseconds(5)) }
        // The held page answers only now, after the refresh replaced the list it was meant to
        // extend. The paging footer that asked for it stays mounted and won't ask again.
        await gate.open()
        await paging.value
        await refreshing.value

        #expect(subject.rowIDs().count == 2, "one row: the dropped page was never reloaded; three: the stale page was appended")
        #expect(subject.rowIDs().first == firstIDs.first)
        #expect(subject.errorMessage() == nil)
    }

    @Test("a page asked for during a cancelled refresh is loaded by the next refresh", arguments: cases)
    func pageAskedForDuringCancelledRefresh(_ testCase: Case) async throws {
        let gate = LoadGate()
        let holding = FailSwitch()
        let (subject, _, _, transport) = await loaded(testCase, holdingFirstPageAt: gate, while: holding)
        let firstIDs = subject.rowIDs()

        holding.isOn = true
        let refreshing = Task { await subject.refresh() }
        await gate.waitUntilEntered(count: 1)
        holding.isOn = false
        await subject.loadNextPage()
        refreshing.cancel()
        await gate.open()
        await refreshing.value

        #expect(subject.rowIDs() == firstIDs)
        #expect(!transport.requests.contains { testCase.isNextPage($0.path ?? "") })

        await subject.refresh()
        #expect(subject.rowIDs().count == 2, "the cancelled refresh dropped the page request")
    }
}

/// Makes a test client's requests fail from a point mid-test.
final class FailSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}
