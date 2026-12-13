import Foundation
import Observation
import RenderAPI

/// Where the workspace sends its logs. Render never returns the token.
struct OwnerLogStream: Hashable, Sendable {
    let endpoint: String
    /// Whether preview environments' logs go to the stream too. Nil when Render sends a value the
    /// app doesn't know.
    let sendsPreviewLogs: Bool?
}

/// Where the workspace sends its metrics. Render never returns the token.
struct MetricsStream: Hashable, Sendable {
    enum Provider: Hashable, Sendable {
        case betterStack, grafana, datadog, newRelic, honeycomb, signoz, groundcover, logfire, custom
        /// A provider the app doesn't know yet; the raw value is shown as-is.
        case other(String)

        init(raw: String) {
            switch raw {
            case "BETTER_STACK": self = .betterStack
            case "GRAFANA": self = .grafana
            case "DATADOG": self = .datadog
            case "NEW_RELIC": self = .newRelic
            case "HONEYCOMB": self = .honeycomb
            case "SIGNOZ": self = .signoz
            case "GROUNDCOVER": self = .groundcover
            case "LOGFIRE": self = .logfire
            case "CUSTOM": self = .custom
            default: self = .other(raw)
            }
        }

        var title: String {
            switch self {
            case .betterStack: "Better Stack"
            case .grafana: "Grafana"
            case .datadog: "Datadog"
            case .newRelic: "New Relic"
            case .honeycomb: "Honeycomb"
            case .signoz: "SigNoz"
            case .groundcover: "groundcover"
            case .logfire: "Logfire"
            case .custom: "Custom"
            case .other(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    let provider: Provider
    let url: String
}

/// One resource whose logs don't follow the workspace's log stream.
struct ResourceLogOverride: Identifiable, Hashable, Sendable {
    enum Setting: Hashable, Sendable {
        /// Sent to its own endpoint instead of the workspace's.
        case send(endpoint: String)
        /// Not sent anywhere.
        case drop
        /// A setting the app doesn't know yet; the raw value is shown as-is.
        case other(String)

        init(raw: String?, endpoint: String?) {
            switch raw {
            case "send": self = .send(endpoint: endpoint ?? "")
            case "drop": self = .drop
            default: self = .other(raw ?? "")
            }
        }
    }

    var id: String { resourceID }
    let resourceID: String
    /// Nil when the lookup found nothing; the ID is shown instead.
    var resourceName: String?
    let setting: Setting

    var displayName: String { resourceName ?? resourceID }
}

/// The workspace's log stream, metrics stream, and per-resource log overrides. Shows each and can
/// remove each; it doesn't create or edit them.
///
/// What the live API showed (2026-12, test workspace), which shaped this:
/// - With nothing set up, `GET /logs/streams/owner/{ownerId}` and `GET /metrics-stream/{ownerId}`
///   answer `404`, so a `404` here means "none" rather than an error.
/// - `GET /logs/streams/resource` answers `null` when there are no overrides
///   (`Scripts/stream-quirks.py`). It returns a plain array with no cursor; any `cursor` is a `400`
///   and `limit` is at most 100. As with registry credentials, one request asks for 100, and a full
///   page says Render may have more.
/// - Overrides carry only a resource ID, so names are looked up as on the Maintenance screen.
/// - Render tests the connection before saving a stream, and a token can't be read back, which is
///   why the app doesn't edit them. Every `DELETE` answers `204`, even when nothing was set.
@MainActor
@Observable
final class StreamsStore {
    /// The most overrides one request returns, and so the most the app can show.
    nonisolated static let overrideLimit = 100

    private(set) var logStream: OwnerLogStream?
    private(set) var metricsStream: MetricsStream?
    /// Sorted by resource name.
    private(set) var overrides: [ResourceLogOverride] = []
    /// Whether the last successful load filled a whole page of overrides, so Render may hold more.
    private(set) var mayHaveMoreOverrides = false

    /// Each part loads on its own, so one failing still shows the other two.
    private(set) var logStreamError: String?
    private(set) var metricsStreamError: String?
    private(set) var overridesError: String?

    /// Where an override's logs go once it's removed: the workspace log stream, nowhere, or
    /// unknown when the workspace stream's last load failed. A stream kept from an earlier load
    /// may be out of date, so a failed load always counts as unknown.
    enum WorkspaceLogDestination: Equatable { case stream, nowhere, unknown }

    var destinationAfterRemovingOverride: WorkspaceLogDestination {
        if logStreamError != nil { return .unknown }
        return logStream == nil ? .nowhere : .stream
    }

    private(set) var hasLoaded = false
    private(set) var isSaving = false
    private(set) var actionResult: ActionResult?

    struct ActionResult: Identifiable, ActionOutcome {
        let id = UUID()
        let message: String
        let isFailure: Bool
    }

    private let client: RenderClient
    let ownerID: String
    /// Bumped by each load and each write, so a load that started before a removal can't put the
    /// removed stream back.
    private var generation = 0

    init(client: RenderClient, ownerID: String) {
        self.client = client
        self.ownerID = ownerID
    }

    func load() async {
        generation += 1
        let current = generation
        let client = client
        let ownerID = ownerID

        async let logs = Self.fetchLogStream(client: client, ownerID: ownerID)
        async let metrics = Self.fetchMetricsStream(client: client, ownerID: ownerID)
        async let overrides = Self.fetchOverrides(client: client, ownerID: ownerID)
        let (logResult, metricsResult, overridesResult) = await (logs, metrics, overrides)

        // A cancelled load isn't a failure, and its name lookups came back empty: keep what's on
        // screen and say nothing.
        guard !Task.isCancelled, current == generation else { return }

        switch logResult {
        case .success(let stream):
            logStream = stream
            logStreamError = nil
        case .failure(let message):
            logStreamError = message
        }
        switch metricsResult {
        case .success(let stream):
            metricsStream = stream
            metricsStreamError = nil
        case .failure(let message):
            metricsStreamError = message
        }
        switch overridesResult {
        case .success(let (listed, mayHaveMore)):
            self.overrides = listed
            mayHaveMoreOverrides = mayHaveMore
            overridesError = nil
        case .failure(let message):
            overridesError = message
        }
        hasLoaded = true
    }

    // MARK: - Removing

    /// Stops sending the workspace's logs. Returns whether Render accepted it.
    @discardableResult
    func removeLogStream() async -> Bool {
        await write(success: "Removed the log stream.") { client, ownerID in
            _ = try await client.api.deleteOwnerLogStream(path: .init(ownerId: ownerID)).noContent
        } apply: { $0.logStream = nil; $0.logStreamError = nil }
    }

    /// Stops sending the workspace's metrics. Returns whether Render accepted it.
    @discardableResult
    func removeMetricsStream() async -> Bool {
        await write(success: "Removed the metrics stream.") { client, ownerID in
            _ = try await client.api.deleteOwnerMetricsStream(path: .init(ownerId: ownerID)).noContent
        } apply: { $0.metricsStream = nil; $0.metricsStreamError = nil }
    }

    /// Puts the resource back on the workspace's log stream. Returns whether Render accepted it.
    @discardableResult
    func removeOverride(_ override: ResourceLogOverride) async -> Bool {
        let resourceID = override.resourceID
        return await write(success: "\(override.displayName) now follows the workspace log stream.") { client, _ in
            _ = try await client.api.deleteResourceLogStream(path: .init(resourceId: resourceID)).noContent
        } apply: { $0.overrides.removeAll { $0.resourceID == resourceID } }
    }

    func dismissActionResult() {
        actionResult = nil
    }

    // MARK: - Internals

    private enum Fetched<Value: Sendable>: Sendable {
        case success(Value)
        case failure(String)
    }

    private func write(
        success: String,
        _ request: @escaping @Sendable (RenderClient, String) async throws -> Void,
        apply: (StreamsStore) -> Void
    ) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        actionResult = nil
        generation += 1
        defer {
            generation += 1
            isSaving = false
        }
        do {
            try await request(client, ownerID)
            apply(self)
            actionResult = ActionResult(message: success, isFailure: false)
            return true
        } catch {
            actionResult = ActionResult(message: Self.message(for: error), isFailure: true)
            return false
        }
    }

    private nonisolated static func fetchLogStream(client: RenderClient, ownerID: String) async -> Fetched<OwnerLogStream?> {
        do {
            let stream = try await client.api.getOwnerLogStream(path: .init(ownerId: ownerID)).ok.body.json
            let sendsPreviewLogs: Bool? = switch stream.preview {
            case "send": true
            case "drop": false
            default: nil
            }
            return .success(OwnerLogStream(endpoint: stream.endpoint ?? "", sendsPreviewLogs: sendsPreviewLogs))
        } catch {
            if case .notFound = RenderError.wrapping(error) { return .success(nil) }
            return .failure(message(for: error))
        }
    }

    private nonisolated static func fetchMetricsStream(client: RenderClient, ownerID: String) async -> Fetched<MetricsStream?> {
        do {
            let stream = try await client.api.getOwnerMetricsStream(path: .init(ownerId: ownerID)).ok.body.json
            return .success(MetricsStream(provider: .init(raw: stream.provider), url: stream.url))
        } catch {
            if case .notFound = RenderError.wrapping(error) { return .success(nil) }
            return .failure(message(for: error))
        }
    }

    private nonisolated static func fetchOverrides(
        client: RenderClient, ownerID: String
    ) async -> Fetched<([ResourceLogOverride], Bool)> {
        do {
            let listed = try await client.api
                .listResourceLogStreams(query: .init(ownerId: [ownerID], limit: overrideLimit))
                .ok.body.json ?? []
            let overrides = listed.compactMap { item -> ResourceLogOverride? in
                guard let resourceID = item.resourceId else { return nil }
                return ResourceLogOverride(
                    resourceID: resourceID,
                    resourceName: nil,
                    setting: .init(raw: item.setting, endpoint: item.endpoint)
                )
            }
            let names = await ResourceNames.lookUp(Set(overrides.map(\.resourceID)), client: client)
            let named = overrides
                .map { override -> ResourceLogOverride in
                    var override = override
                    override.resourceName = names[override.resourceID] ?? nil
                    return override
                }
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            return .success((named, listed.count >= overrideLimit))
        } catch {
            return .failure(message(for: error))
        }
    }

    private nonisolated static func message(for error: any Error) -> String {
        RenderError.wrapping(error).errorDescription ?? "Something went wrong."
    }
}
