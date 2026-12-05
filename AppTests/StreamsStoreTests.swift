import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// The workspace's log stream, metrics stream and resource log overrides, as the live API answers them.
@MainActor
@Suite("Log and metrics streams")
struct StreamsStoreTests {
    private nonisolated static let notFound = (404, #"{"message":"not found"}"#)
    private nonisolated static let logStream = #"{"ownerId":"tea-1","endpoint":"logs.example.com:6514","preview":"drop"}"#
    private nonisolated static let metricsStream = #"{"ownerId":"tea-1","provider":"QUANTUM_METRICS","url":"https://otel.example.com"}"#
    private nonisolated static let overrides = """
    [{"endpoint":"other.example.com:6514","resourceId":"srv-web","setting":"send"},\
    {"endpoint":"","resourceId":"dpg-db","setting":"drop"},\
    {"endpoint":"","resourceId":"red-gone","setting":"mirror"},\
    {"endpoint":"","resourceId":"zzz-odd","setting":"drop"}]
    """

    /// Answers the three reads and the name lookups for `overrides`; anything not listed is a 404.
    private nonisolated static func routes(
        logs: (Int, String) = (200, logStream),
        metrics: (Int, String) = (200, metricsStream),
        list: (Int, String) = (200, overrides)
    ) -> @Sendable (HTTPRequest.Method, String) -> (status: Int, body: String) {
        { method, path in
            switch (method, path) {
            case (.get, "/logs/streams/owner/tea-1"): logs
            case (.get, "/metrics-stream/tea-1"): metrics
            case (.get, _) where path.hasPrefix("/logs/streams/resource?"): list
            case (.get, "/services/srv-web"):
                (200, Fixtures.serviceJSON(id: "srv-web", type: "web_service", details: Fixtures.serviceDetailsJSON(for: "web_service"))
                    .replacingOccurrences(of: #""name":"api""#, with: #""name":"web""#))
            case (.delete, _): (204, "")
            default: notFound
            }
        }
    }

    @Test("a workspace with nothing set up shows none of each, not an error")
    func nothingSetUp() async {
        // Measured live: both owner reads 404 and the override list is `null` when there's nothing.
        let (client, transport) = methodRouted(Self.routes(logs: Self.notFound, metrics: Self.notFound, list: (200, "null")))
        let store = StreamsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.hasLoaded)
        #expect(store.logStream == nil)
        #expect(store.metricsStream == nil)
        #expect(store.overrides.isEmpty)
        #expect(store.logStreamError == nil)
        #expect(store.metricsStreamError == nil)
        #expect(store.overridesError == nil)
        let listPath = transport.requests.compactMap(\.path).first { $0.hasPrefix("/logs/streams/resource?") } ?? ""
        #expect(listPath.contains("ownerId=tea-1"))
        #expect(listPath.contains("limit=100"))
    }

    @Test("streams and overrides decode unknown values, look up names, and sort by name")
    func everythingSetUp() async {
        let (client, _) = methodRouted(Self.routes())
        let store = StreamsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.logStream == OwnerLogStream(endpoint: "logs.example.com:6514", sendsPreviewLogs: false))
        #expect(store.metricsStream?.provider == .other("QUANTUM_METRICS"))
        #expect(store.metricsStream?.provider.title == "Quantum Metrics")
        #expect(store.metricsStream?.url == "https://otel.example.com")
        // Resources whose lookup fails, or whose prefix isn't known, fall back to their IDs, sorted
        // among the names.
        #expect(store.overrides.map(\.displayName) == ["dpg-db", "red-gone", "web", "zzz-odd"])
        #expect(store.overrides.map(\.setting) == [
            .drop, .other("mirror"), .send(endpoint: "other.example.com:6514"), .drop,
        ])
        #expect(store.mayHaveMoreOverrides == false)
    }

    @Test("a known provider has its name")
    func providerTitles() {
        #expect(MetricsStream.Provider(raw: "NEW_RELIC").title == "New Relic")
        #expect(MetricsStream.Provider(raw: "CUSTOM") == .custom)
    }

    @Test("one part failing still shows the other two, and a refresh failure keeps what was shown")
    func partialFailure() async {
        let failing = LockedFlag()
        let (client, _) = methodRouted { method, path in
            if failing.value, path == "/metrics-stream/tea-1" { return (500, #"{"message":"boom"}"#) }
            return Self.routes()(method, path)
        }
        let store = StreamsStore(client: client, ownerID: "tea-1")
        await store.load()

        failing.value = true
        await store.load()

        #expect(store.metricsStreamError != nil)
        #expect(store.metricsStream?.url == "https://otel.example.com", "a failed refresh keeps the last answer")
        #expect(store.logStream != nil)
        #expect(store.logStreamError == nil)
        #expect(store.overrides.count == 4)
    }

    @Test("removing an override goes to the workspace stream, nowhere, or somewhere unknown")
    func destinationAfterRemovingOverride() async {
        let logStreamFails = LockedFlag()
        let noLogStream = LockedFlag()
        let (client, _) = methodRouted { method, path in
            if path == "/logs/streams/owner/tea-1" {
                if logStreamFails.value { return (500, #"{"message":"boom"}"#) }
                if noLogStream.value { return (404, #"{"message":"not found"}"#) }
            }
            return Self.routes()(method, path)
        }
        let store = StreamsStore(client: client, ownerID: "tea-1")
        await store.load()
        #expect(store.destinationAfterRemovingOverride == .stream)

        logStreamFails.value = true
        await store.load()
        #expect(store.logStream != nil, "a failed refresh keeps the last answer")
        #expect(store.destinationAfterRemovingOverride == .unknown, "a kept stream may be out of date")

        logStreamFails.value = false
        noLogStream.value = true
        await store.load()
        #expect(store.destinationAfterRemovingOverride == .nowhere)

        let failsFirst = StreamsStore(client: client, ownerID: "tea-1")
        noLogStream.value = false
        logStreamFails.value = true
        await failsFirst.load()
        #expect(failsFirst.logStream == nil)
        #expect(failsFirst.destinationAfterRemovingOverride == .unknown, "not the same as no stream")
    }

    @Test("removing a stream after a failed refresh clears the stale error")
    func removeAfterFailedRefresh() async {
        let failing = LockedFlag()
        let (client, _) = methodRouted { method, path in
            if failing.value, method == .get,
               path == "/logs/streams/owner/tea-1" || path == "/metrics-stream/tea-1" {
                return (500, #"{"message":"boom"}"#)
            }
            return Self.routes()(method, path)
        }
        let store = StreamsStore(client: client, ownerID: "tea-1")
        await store.load()
        failing.value = true
        await store.load()
        #expect(store.logStreamError != nil)
        #expect(store.metricsStreamError != nil)

        #expect(await store.removeLogStream())
        #expect(await store.removeMetricsStream())

        #expect(store.logStream == nil)
        #expect(store.logStreamError == nil, "Render just confirmed there's no stream")
        #expect(store.metricsStream == nil)
        #expect(store.metricsStreamError == nil)
        #expect(store.destinationAfterRemovingOverride == .nowhere)
    }

    @Test("a full page of overrides says Render may have more")
    func fullPage() async {
        let page = "[" + (0..<StreamsStore.overrideLimit)
            .map { #"{"endpoint":"","resourceId":"zzz-\#($0)","setting":"drop"}"# }
            .joined(separator: ",") + "]"
        let (client, _) = methodRouted(Self.routes(list: (200, page)))
        let store = StreamsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.overrides.count == StreamsStore.overrideLimit)
        #expect(store.mayHaveMoreOverrides)
    }

    // MARK: - Removing

    @Test("removing each part deletes it on Render and from the screen")
    func removals() async throws {
        let (client, transport) = methodRouted(Self.routes())
        let store = StreamsStore(client: client, ownerID: "tea-1")
        await store.load()

        #expect(await store.removeLogStream())
        #expect(store.logStream == nil)
        #expect(await store.removeMetricsStream())
        #expect(store.metricsStream == nil)
        let web = try #require(store.overrides.first { $0.resourceID == "srv-web" })
        #expect(await store.removeOverride(web))
        #expect(!store.overrides.contains { $0.resourceID == "srv-web" })
        #expect(store.actionResult?.message == "web now follows the workspace log stream.")
        #expect(store.actionResult?.isFailure == false)

        let deletes = transport.requests.filter { $0.method == .delete }.compactMap(\.path)
        #expect(deletes == ["/logs/streams/owner/tea-1", "/metrics-stream/tea-1", "/logs/streams/resource/srv-web"])
    }

    @Test("a refused removal keeps the stream on screen and says why")
    func refusedRemoval() async {
        let (client, _) = methodRouted { method, path in
            if method == .delete { return (403, #"{"message":"not allowed"}"#) }
            return Self.routes()(method, path)
        }
        let store = StreamsStore(client: client, ownerID: "tea-1")
        await store.load()

        #expect(await store.removeMetricsStream() == false)

        #expect(store.metricsStream != nil)
        #expect(store.actionResult?.isFailure == true)
    }

    // MARK: - Cancelling

    @Test("a load cancelled during its name lookups saves nothing")
    func cancelledDuringLookups() async throws {
        let route = Self.routes()
        let transport = StubTransport { request, _, _ in
            let path = request.path ?? ""
            if path.hasPrefix("/services/") { try await Task.sleep(for: .seconds(30)) }
            let answer = route(request.method, path)
            var response = HTTPResponse(status: .init(code: answer.status))
            response.headerFields = [.contentType: "application/json"]
            return (response, answer.body.isEmpty ? nil : HTTPBody(answer.body))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = StreamsStore(client: client, ownerID: "tea-1")

        let task = Task { await store.load() }
        while !transport.requests.contains(where: { $0.path?.hasPrefix("/services/") == true }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value

        #expect(store.hasLoaded == false, "a cancelled lookup would list resources by their IDs")
        #expect(store.overrides.isEmpty)
        #expect(store.logStream == nil)
        #expect(store.overridesError == nil)
    }
}
