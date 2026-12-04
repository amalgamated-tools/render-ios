import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Registry credentials and dedicated IP sets: decoding, unknown values, ordering, and limits.
@MainActor
@Suite("Registry credentials and dedicated IPs")
struct RegistryAndIPStoresTests {
    private nonisolated static func credentialJSON(id: String, name: String, registry: String) -> String {
        #"{"id":"\#(id)","name":"\#(name)","registry":"\#(registry)","username":"bot","updatedAt":"2026-11-17T01:28:53.889798Z"}"#
    }

    private nonisolated static func ipSetJSON(
        id: String, name: String, region: String, status: String, environments: [String] = [], ips: [String] = ["203.0.113.4"]
    ) -> String {
        let envs = environments.map { #""\#($0)""# }.joined(separator: ",")
        let addresses = ips.map { #""\#($0)""# }.joined(separator: ",")
        return #"{"id":"\#(id)","name":"\#(name)","description":"","ownerId":"tea-1","region":"\#(region)","environmentIds":[\#(envs)],"ips":[\#(addresses)],"status":"\#(status)","createdAt":"2026-11-01T00:00:00Z"}"#
    }

    /// A client whose requests to paths starting with `stall` hang until cancelled; others get `body`.
    private nonisolated static func stalling(_ stall: String, body: String) -> (RenderClient, StubTransport) {
        let transport = StubTransport { request, _, _ in
            if request.path?.hasPrefix(stall) == true { try await Task.sleep(for: .seconds(30)) }
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            return (response, HTTPBody(body))
        }
        return (RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport), transport)
    }

    /// Starts `load`, waits for a request to `path`, then cancels the load and waits for it to end.
    private func cancel(_ load: @escaping @MainActor () async -> Void, at path: String, on transport: StubTransport) async throws {
        let task = Task { await load() }
        while !transport.requests.contains(where: { $0.path?.hasPrefix(path) == true }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
    }

    // MARK: - Registry credentials

    @Test("credentials decode an unknown registry, sort by name, and ask for one full page")
    func credentialsLoad() async {
        let (client, transport) = methodRouted { _, path in
            guard path.hasPrefix("/registrycredentials") else { return (404, #"{"message":"not found"}"#) }
            return (200, "[" + [
                Self.credentialJSON(id: "rgc-b", name: "zeta", registry: "GITHUB"),
                Self.credentialJSON(id: "rgc-a", name: "Alpha", registry: "QUAY"),
            ].joined(separator: ",") + "]")
        }
        let store = RegistryCredentialsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.credentials.map(\.id) == ["rgc-a", "rgc-b"])
        #expect(store.credentials.first?.registry == .other("QUAY"))
        #expect(store.credentials.last?.registry.title == "GitHub")
        #expect(store.mayHaveMore == false)
        let path = transport.requests.first?.path ?? ""
        #expect(path.contains("ownerId=tea-1"))
        #expect(path.contains("limit=100"))
    }

    @Test("a full page of credentials says Render may have more")
    func credentialsFullPage() async {
        let page = "[" + (0..<RegistryCredentialsStore.limit)
            .map { Self.credentialJSON(id: "rgc-\($0)", name: "cred \($0)", registry: "DOCKER") }
            .joined(separator: ",") + "]"
        let (client, _) = methodRouted { _, _ in (200, page) }
        let store = RegistryCredentialsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.credentials.count == RegistryCredentialsStore.limit)
        #expect(store.mayHaveMore)
    }

    @Test("a failed credential load shows an error and keeps the last list")
    func credentialsFailure() async {
        let answers = FetchCounter()
        let (client, _) = methodRouted { _, _ in
            answers.next() == 0
                ? (200, "[" + Self.credentialJSON(id: "rgc-a", name: "a", registry: "GITLAB") + "]")
                : (500, #"{"message":"boom"}"#)
        }
        let store = RegistryCredentialsStore(client: client, ownerID: "tea-1")

        await store.load()
        await store.load()

        #expect(store.hasLoaded)
        #expect(store.errorMessage != nil)
        #expect(store.credentials.map(\.id) == ["rgc-a"])
    }

    @Test("a credential load cancelled during the request shows no error")
    func credentialsCancelled() async throws {
        let (client, transport) = Self.stalling("/registrycredentials", body: "[]")
        let store = RegistryCredentialsStore(client: client, ownerID: "tea-1")

        try await cancel({ await store.load() }, at: "/registrycredentials", on: transport)

        #expect(store.errorMessage == nil)
        #expect(!store.hasLoaded)
    }

    // MARK: - Dedicated IPs

    @Test("IP sets decode unknown statuses and regions, name their environments, and sort by region")
    func ipSetsLoad() async {
        let (client, transport) = methodRouted { _, path in
            if path.hasPrefix("/dedicated-ips") {
                return (200, "[" + [
                    Self.ipSetJSON(id: "dip-o", name: "egress", region: "oregon", status: "RUNNING", environments: ["evm-known", "evm-gone"]),
                    Self.ipSetJSON(id: "dip-n", name: "new", region: "mumbai", status: "MIGRATING", ips: []),
                ].joined(separator: ",") + "]")
            }
            if path.hasPrefix("/environments/evm-known") {
                return (200, #"{"id":"evm-known","name":"production","projectId":"prj-1","protectedStatus":"unprotected","networkIsolationEnabled":false,"serviceIds":[],"databasesIds":[],"redisIds":[],"envGroupIds":[]}"#)
            }
            return (404, #"{"message":"not found"}"#)
        }
        let store = DedicatedIPsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.sets.map(\.id) == ["dip-n", "dip-o"])
        let new = store.set(id: "dip-n")
        #expect(new?.status == .other("MIGRATING"))
        #expect(new?.regionTitle == "Mumbai")
        #expect(new?.environments.isEmpty == true)
        let oregon = store.set(id: "dip-o")
        #expect(oregon?.status.title == "Active")
        #expect(oregon?.addresses == ["203.0.113.4"])
        #expect(oregon?.environments.map(\.displayName) == ["production", "evm-gone"])
        #expect(transport.requests.first?.path?.contains("ownerId=tea-1") == true)
    }

    @Test("a load cancelled while naming environments keeps nothing")
    func ipSetsCancelledDuringNames() async throws {
        let list = "[" + Self.ipSetJSON(id: "dip-o", name: "egress", region: "oregon", status: "RUNNING", environments: ["evm-1"]) + "]"
        let (client, transport) = Self.stalling("/environments/", body: list)
        let store = DedicatedIPsStore(client: client, ownerID: "tea-1")

        try await cancel({ await store.load() }, at: "/environments/", on: transport)

        #expect(store.sets.isEmpty, "no sets saved with IDs in place of names")
        #expect(!store.hasLoaded)
        #expect(store.errorMessage == nil)
    }

    @Test("a load cancelled during the IP set request shows no error")
    func ipSetsCancelledDuringList() async throws {
        let (client, transport) = Self.stalling("/dedicated-ips", body: "[]")
        let store = DedicatedIPsStore(client: client, ownerID: "tea-1")

        try await cancel({ await store.load() }, at: "/dedicated-ips", on: transport)

        #expect(store.errorMessage == nil)
        #expect(!store.hasLoaded)
    }

    @Test("a failed IP set load shows an error")
    func ipSetsFailure() async {
        let (client, _) = methodRouted { _, _ in (403, #"{"message":"forbidden"}"#) }
        let store = DedicatedIPsStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.hasLoaded)
        #expect(store.errorMessage != nil)
        #expect(store.sets.isEmpty)
    }
}
