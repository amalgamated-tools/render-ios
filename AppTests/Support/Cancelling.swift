import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport

/// The path prefixes whose requests hang until cancelled. Changeable mid-test, so a store can load
/// once normally and then have its refresh held.
final class StalledPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var prefixes: [String]

    init(_ prefixes: [String] = []) { self.prefixes = prefixes }

    func stall(_ prefix: String) { lock.withLock { prefixes.append(prefix) } }
    func releaseAll() { lock.withLock { prefixes.removeAll() } }
    func matches(_ path: String) -> Bool { lock.withLock { prefixes.contains { path.hasPrefix($0) } } }
}

/// A client whose requests to `stalled` paths hang until cancelled; the rest get `route`'s answer.
func stallingClient(
    _ stalled: StalledPaths,
    route: @escaping @Sendable (String) -> (status: Int, body: String)
) -> (client: RenderClient, transport: StubTransport) {
    let transport = StubTransport { request, _, _ in
        let path = request.path ?? ""
        if stalled.matches(path) { try await Task.sleep(for: .seconds(30)) }
        let answer = route(path)
        var response = HTTPResponse(status: .init(code: answer.status))
        response.headerFields = [.contentType: "application/json"]
        return (response, answer.body.isEmpty ? nil : HTTPBody(answer.body))
    }
    return (RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport), transport)
}

/// A client whose requests to paths starting with `prefix` hang until cancelled; others get `body`.
func stallingClient(_ prefix: String, body: String) -> (client: RenderClient, transport: StubTransport) {
    stallingClient(StalledPaths([prefix])) { _ in (200, body) }
}

/// Starts `load`, waits for it to send a new request to `path`, then cancels it and waits for it to end.
@MainActor
func cancel(_ load: @escaping @MainActor () async -> Void, at path: String, on transport: StubTransport) async throws {
    func sent() -> Int { transport.requests.filter { $0.path?.hasPrefix(path) == true }.count }
    let before = sent()
    let task = Task { await load() }
    while sent() == before {
        try await Task.sleep(for: .milliseconds(5))
    }
    task.cancel()
    await task.value
}

/// Like `cancel(_:at:on:)`, but first waits for requests to every path in `answered`, then gives
/// their answers a moment to land, so the cancel hits only what's still out. An `answered` path
/// matches exactly, ignoring the query, so "/flow-runs/frn-1" doesn't match its steps request.
@MainActor
func cancel(
    _ load: @escaping @MainActor () async -> Void,
    at path: String,
    after answered: [String],
    on transport: StubTransport
) async throws {
    func sent(_ exact: String) -> Bool {
        transport.requests.contains { $0.path?.split(separator: "?", maxSplits: 1).first.map(String.init) == exact }
    }
    func sentPrefix(_ prefix: String) -> Bool { transport.requests.contains { $0.path?.hasPrefix(prefix) == true } }
    let task = Task { await load() }
    while !(answered.allSatisfy(sent) && sentPrefix(path)) {
        try await Task.sleep(for: .milliseconds(5))
    }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await task.value
}
