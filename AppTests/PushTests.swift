import Foundation
import HTTPTypes
import RenderAPI
import Testing

@testable import RenderiOS

/// Push through the relay: the text the extension shows, the relay client, the push store, and
/// not showing a failure twice.
@MainActor
@Suite("Push")
struct PushTests {
    // MARK: - Fakes

    /// The relay, as the app sees it: answers by method and path, and records every request.
    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _answers: [String: (Int, String)] = [:]
        private var _unreachable = false

        var requests: [URLRequest] { lock.withLock { _requests } }
        var calls: [String] {
            requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }
        }
        /// Keyed by "METHOD /path". Anything unlisted answers 204.
        func answer(_ key: String, _ status: Int, _ body: String = "") { lock.withLock { _answers[key] = (status, body) } }
        func unreachable(_ isUnreachable: Bool = true) { lock.withLock { _unreachable = isUnreachable } }

        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            let key = "\(request.httpMethod ?? "") \(request.url?.path() ?? "")"
            let (answer, unreachable) = lock.withLock {
                _requests.append(request)
                return (_answers[key] ?? (204, ""), _unreachable)
            }
            if unreachable { throw URLError(.notConnectedToInternet) }
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.0, httpVersion: nil, headerFields: nil)!
            return (Data(answer.1.utf8), response)
        }
    }

    /// Holds the relay's answer to every PUT until released, to catch a registration in flight.
    private actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private(set) var arrived = 0

        func wait() async {
            arrived += 1
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private static let base = URL(string: "https://relay.example.com")!
    private static let hookURL = "https://relay.example.com/hooks/tea-1"
    private static let statusOff = #"{"enabled":false,"webhookURL":"https://relay.example.com/hooks/tea-1"}"#
    private static let statusOn = #"{"enabled":true,"webhookURL":"https://relay.example.com/hooks/tea-1"}"#

    private func client(_ relay: Relay, credential: String? = "rnd_key", gate: Gate? = nil) -> PushRelayClient {
        PushRelayClient(baseURL: Self.base, credential: { credential }, send: { request in
            if request.httpMethod == "PUT", let gate { await gate.wait() }
            return try relay.send(request)
        })
    }

    private struct Harness {
        let store: PushStore
        let relay: Relay
        let watchlist: WatchlistStore
        let defaults: UserDefaults
        let shared: UserDefaults
        let registrations: LockedCounter
    }

    private func harness(
        relay: Relay = Relay(),
        defaults: UserDefaults = makeTestDefaults(),
        allowed: Bool = true,
        gate: Gate? = nil,
        render: @escaping @Sendable (HTTPRequest.Method, String) -> (status: Int, body: String) = { _, _ in (200, "[]") }
    ) -> (Harness, SentRequests) {
        let watchlist = WatchlistStore(defaults: makeTestDefaults())
        let shared = makeTestDefaults()
        let registrations = LockedCounter()
        let (renderClient, sent) = recordingClient(render)
        let store = PushStore(
            relay: client(relay, gate: gate),
            watchlist: watchlist,
            defaults: defaults,
            sharedDefaults: shared,
            sandbox: true,
            registerForRemote: { _ = registrations.next() },
            requestAuthorization: { allowed },
            makeClient: { renderClient }
        )
        return (Harness(store: store, relay: relay, watchlist: watchlist, defaults: defaults, shared: shared,
                        registrations: registrations), sent)
    }

    private static let token = Data([0xAB, 0x01, 0xFF])
    private static let tokenHex = "ab01ff"

    private func body(_ request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
    }

    // MARK: - What the extension shows

    @Test("A push gets the watched service's name and what happened")
    func fillsNameAndBody() {
        var title = "Render"
        var body = "A watched service needs attention."
        let changed = PushContent.fill(
            title: &title, body: &body,
            userInfo: ["serviceID": "srv-1", "eventType": "server_failed"],
            names: ["srv-1": "api"]
        )
        #expect(changed)
        #expect(title == "api")
        #expect(body == "Server failed")
    }

    @Test("A failed deploy says so; anything unexpected keeps the relay's wording")
    func deployAndUnknown() {
        #expect(PushContent.body(eventType: "deploy_ended", status: "failed") == "Deploy failed")
        #expect(PushContent.body(eventType: "deploy_ended", status: "succeeded") == nil)
        #expect(PushContent.body(eventType: "deploy_started", status: nil) == nil)

        var title = "Render"
        var body = "A watched service needs attention."
        let changed = PushContent.fill(
            title: &title, body: &body,
            userInfo: ["serviceID": "srv-unknown", "eventType": "something_new"],
            names: ["srv-1": "api"]
        )
        #expect(!changed)
        #expect(title == "Render")
        #expect(body == "A watched service needs attention.")
    }

    @Test("Push wording matches the events list, so push and polling describe a failure the same way")
    func wordingMatchesEventsList() throws {
        for (raw, text) in PushContent.displayNames {
            let type = try #require(Components.Schemas.ServiceEventWithCursor.EventPayload._TypePayload(rawValue: raw))
            #expect(type.displayName == text, "\(raw)")
        }
    }

    @Test("The webhook sends every event the relay pushes")
    func webhookEventTypes() {
        let types = Set(PushContent.webhookEventTypes)
        #expect(types.contains("deploy_ended"))
        #expect(types.isSuperset(of: PushContent.displayNames.keys))
        #expect(types.count == PushContent.displayNames.count + 1)
    }

    // MARK: - Not showing a failure twice

    @Test("A poll skips failures a push already put on the lock screen")
    func skipsPushedEvents() {
        let date = Date()
        let alerts = [
            FailureAlert(id: "a", serviceID: "srv-1", ownerID: "tea-1", serviceName: "api", summary: "x", occurredAt: date, eventID: "evt-pushed"),
            FailureAlert(id: "b", serviceID: "srv-1", ownerID: "tea-1", serviceName: "api", summary: "y", occurredAt: date, eventID: "evt-new"),
            FailureAlert(id: "c", serviceID: "srv-1", ownerID: "tea-1", serviceName: "api", summary: "z", occurredAt: date),
        ]
        let kept = NotificationScheduler.notYetShown(alerts, deliveredEventIDs: ["evt-pushed"])
        #expect(kept.map(\.id) == ["b", "c"])
    }

    @Test("Pushes are remembered after leaving Notification Center, newest kept")
    func pushedHistory() {
        let defaults = makeTestDefaults()
        PushContent.recordPushed(eventID: "evt-1", in: defaults)
        PushContent.recordPushed(eventID: "evt-2", in: defaults)
        PushContent.recordPushed(eventID: "evt-1", in: defaults)
        #expect(PushContent.pushedEventIDs(in: defaults) == ["evt-2", "evt-1"])

        for i in 0 ..< PushContent.pushedLimit { PushContent.recordPushed(eventID: "evt-x\(i)", in: defaults) }
        let ids = PushContent.pushedEventIDs(in: defaults)
        #expect(ids.count == PushContent.pushedLimit)
        #expect(!ids.contains("evt-1"))
        #expect(ids.last == "evt-x\(PushContent.pushedLimit - 1)")
    }

    // MARK: - The relay client

    @Test("Calls carry the credential, except unregistering")
    func credentialOnCalls() async throws {
        let relay = Relay()
        let api = client(relay)
        try await api.register(ownerID: "tea-1", token: "ab", sandbox: true, serviceIDs: ["srv-1"])
        try await api.unregister(ownerID: "tea-1", token: "ab")

        #expect(relay.calls == ["PUT /workspaces/tea-1/devices/ab", "DELETE /workspaces/tea-1/devices/ab"])
        #expect(relay.requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer rnd_key")
        #expect(relay.requests[1].value(forHTTPHeaderField: "Authorization") == nil)
        let sent = body(relay.requests[0])
        #expect(sent["sandbox"] as? Bool == true)
        #expect(sent["serviceIds"] as? [String] == ["srv-1"])
    }

    @Test("Signed out, the client doesn't call the relay")
    func signedOut() async {
        let relay = Relay()
        await #expect(throws: PushRelayClient.Failure.notSignedIn) {
            try await client(relay, credential: nil).enable(ownerID: "tea-1")
        }
        #expect(relay.calls.isEmpty)
    }

    @Test("The relay's errors become sentences, and 409 means different things on different calls")
    func errors() async {
        let relay = Relay()
        relay.answer("PUT /workspaces/tea-1/devices/ab", 409, #"{"message":"push is not enabled for this workspace"}"#)
        relay.answer("PUT /workspaces/tea-1", 409, #"{"message":"no webhook points at this relay"}"#)
        relay.answer("DELETE /workspaces/tea-1", 403, #"{"message":"only a workspace admin can turn off push"}"#)
        relay.answer("GET /workspaces/tea-1", 500, "oops")
        let api = client(relay)

        await #expect(throws: PushRelayClient.Failure.workspaceOff) {
            try await api.register(ownerID: "tea-1", token: "ab", sandbox: false, serviceIDs: [])
        }
        await #expect(throws: PushRelayClient.Failure.noWebhook("No webhook points at this relay.")) {
            try await api.enable(ownerID: "tea-1")
        }
        await #expect(throws: PushRelayClient.Failure.forbidden("Only a workspace admin can turn off push.")) {
            try await api.disable(ownerID: "tea-1")
        }
        await #expect(throws: PushRelayClient.Failure.failed("The push relay answered with an error (500).")) {
            _ = try await api.status(ownerID: "tea-1")
        }
    }

    @Test("Without a relay URL, push is hidden")
    func unconfigured() {
        #expect(PushRelayClient.configured(credential: { nil }, bundle: Bundle(for: BundleMarker.self)) == nil)
        let watchlist = WatchlistStore(defaults: makeTestDefaults())
        let store = PushStore(
            relay: nil, watchlist: watchlist, defaults: makeTestDefaults(), sharedDefaults: makeTestDefaults(),
            sandbox: true, registerForRemote: {}, requestAuthorization: { true },
            makeClient: { recordingClient { _, _ in (200, "[]") }.client }
        )
        #expect(!store.isAvailable)
        #expect(!store.isOn)
    }

    // MARK: - This phone

    @Test("Turning on asks Apple for a token, then registers watched services per workspace")
    func turnOnRegisters() async {
        let (h, _) = harness()
        _ = h.watchlist.add(id: "srv-2", ownerID: "tea-1", name: "worker")
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        _ = h.watchlist.add(id: "srv-9", ownerID: "tea-2", name: "other")

        await h.store.turnOn()
        #expect(h.store.isOn)
        #expect(h.registrations.value == 1)
        #expect(h.relay.calls.isEmpty, "no token yet")

        await h.store.receivedDeviceToken(Self.token)
        #expect(Set(h.relay.calls) == [
            "PUT /workspaces/tea-1/devices/\(Self.tokenHex)",
            "PUT /workspaces/tea-2/devices/\(Self.tokenHex)",
        ])
        let tea1 = h.relay.requests.first { $0.url!.path().contains("tea-1") }!
        #expect(body(tea1)["serviceIds"] as? [String] == ["srv-1", "srv-2"])
        #expect(h.store.workspaces["tea-1"] == .on)
        #expect(PushContent.savedNames(in: h.shared) == ["srv-1": "api", "srv-2": "worker", "srv-9": "other"])
    }

    @Test("Refused notification permission leaves push off")
    func refusedPermission() async {
        let (h, _) = harness(allowed: false)
        await h.store.turnOn()
        #expect(!h.store.isOn)
        #expect(h.registrations.value == 0)
        #expect(h.store.errorMessage?.contains("Settings") == true)
    }

    @Test("A workspace nobody turned on shows as off, without an error")
    func workspaceOff() async {
        let relay = Relay()
        relay.answer("PUT /workspaces/tea-1/devices/\(Self.tokenHex)", 409, #"{"message":"push is not enabled"}"#)
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        #expect(h.store.workspaces["tea-1"] == .off)
        #expect(h.store.errorMessage == nil)
    }

    @Test("A workspace another admin turned on registers the phone when the settings screen checks it")
    func workspaceTurnedOnElsewhere() async {
        let relay = Relay()
        let put = "PUT /workspaces/tea-1/devices/\(Self.tokenHex)"
        relay.answer(put, 409, #"{"message":"push is not enabled"}"#)
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        #expect(h.store.workspaces["tea-1"] == .off)

        relay.answer(put, 204)
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOn)
        await h.store.refreshStatus(ownerID: "tea-1")
        #expect(h.relay.calls.filter { $0 == put }.count == 2)
        #expect(h.store.workspaces["tea-1"] == .on)

        // Turned off and on again elsewhere, which drops every registration on the relay. The
        // phone's own record still says registered, so the check registers again regardless.
        await h.store.refreshStatus(ownerID: "tea-1")
        #expect(h.relay.calls.filter { $0 == put }.count == 3)
    }

    @Test("A registration whose answer was lost is still removed when push is turned off")
    func lostAnswerStillUnregisters() async {
        let relay = Relay()
        relay.unreachable()
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)

        relay.unreachable(false)
        await h.store.turnOff()
        #expect(h.relay.calls.last == "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)")
    }

    @Test("A registration refused before sign-in isn't kept for removal")
    func signedOutRefusalNotKept() async {
        let relay = Relay()
        relay.answer("PUT /workspaces/tea-1/devices/\(Self.tokenHex)", 401)
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        await h.store.turnOff()
        #expect(!h.relay.calls.contains { $0.hasPrefix("DELETE") })
    }

    @Test("A token that arrives before sign-in shows no error, and the next sync registers")
    func tokenBeforeSignIn() async {
        let relay = Relay()
        relay.answer("PUT /workspaces/tea-1/devices/\(Self.tokenHex)", 401)
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        #expect(h.store.errorMessage == nil)

        relay.answer("PUT /workspaces/tea-1/devices/\(Self.tokenHex)", 204)
        await h.store.sync()
        #expect(h.relay.calls.filter { $0.hasPrefix("PUT") }.count == 2)
        #expect(h.store.errorMessage == nil)
    }

    @Test("Unwatching the last service in a workspace unregisters from it")
    func unwatchUnregisters() async {
        let (h, _) = harness()
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)

        h.watchlist.remove(id: "srv-1")
        await h.store.sync()
        #expect(h.relay.calls.last == "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)")
        #expect(PushContent.savedNames(in: h.shared).isEmpty)

        // Already unregistered, so another sync calls nothing.
        let count = h.relay.calls.count
        await h.store.sync()
        #expect(h.relay.calls.count == count)
    }

    @Test("Turning off unregisters everywhere, and survives a relaunch")
    func turnOffUnregisters() async {
        let defaults = makeTestDefaults()
        let (h, _) = harness(defaults: defaults)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)

        // A relaunch remembers the choice, the token and where it's registered.
        let (relaunched, _) = harness(relay: h.relay, defaults: defaults)
        #expect(relaunched.store.isOn)
        relaunched.store.launched()
        #expect(relaunched.registrations.value == 1)

        await relaunched.store.turnOff()
        #expect(!relaunched.store.isOn)
        #expect(h.relay.calls.last == "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)")
        #expect(h.relay.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Turning off while a first registration is in flight unregisters once it lands")
    func turnOffDuringRegistration() async {
        let gate = Gate()
        let (h, _) = harness(gate: gate)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        let registering = Task { await h.store.receivedDeviceToken(Self.token) }
        while await gate.arrived == 0 { await Task.yield() }

        let turningOff = Task { await h.store.turnOff() }
        await Task.yield()
        await gate.release()
        await registering.value
        await turningOff.value
        #expect(h.relay.calls == [
            "PUT /workspaces/tea-1/devices/\(Self.tokenHex)",
            "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)",
        ])
        // Nothing left to remove.
        await h.store.sync()
        #expect(h.relay.calls.count == 2)
    }

    @Test("An unregister that fails is kept, and retried by a later sync while off")
    func failedUnregisterRetries() async {
        let defaults = makeTestDefaults()
        let (h, _) = harness(defaults: defaults)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)

        h.relay.answer("DELETE /workspaces/tea-1/devices/\(Self.tokenHex)", 503)
        await h.store.turnOff()
        #expect(h.store.errorMessage == nil)
        #expect(h.relay.calls.last == "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)")

        // Relaunched with push off, a sync tries again, and stops once the relay agrees.
        h.relay.answer("DELETE /workspaces/tea-1/devices/\(Self.tokenHex)", 204)
        let (relaunched, _) = harness(relay: h.relay, defaults: defaults)
        #expect(!relaunched.store.isOn)
        await relaunched.store.sync()
        #expect(h.relay.calls.suffix(2) == [
            "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)",
            "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)",
        ])
        let count = h.relay.calls.count
        await relaunched.store.sync()
        #expect(h.relay.calls.count == count)
    }

    @Test("Unwatching the last service keeps a failed unregister for the next sync")
    func failedUnwatchRetries() async {
        let (h, _) = harness()
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        h.watchlist.remove(id: "srv-1")
        h.relay.answer("DELETE /workspaces/tea-1/devices/\(Self.tokenHex)", 503)
        await h.store.sync()
        h.relay.answer("DELETE /workspaces/tea-1/devices/\(Self.tokenHex)", 204)
        await h.store.sync()
        #expect(h.relay.calls.filter { $0.hasPrefix("DELETE") }.count == 2)
    }

    @Test("A new token from Apple replaces the old registration")
    func tokenChange() async {
        let (h, _) = harness()
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        await h.store.receivedDeviceToken(Data([0x01]))
        #expect(Array(h.relay.calls.suffix(2)) == [
            "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)",
            "PUT /workspaces/tea-1/devices/01",
        ])
    }

    @Test("An unreachable relay is reported, and the next sync tries again")
    func unreachable() async {
        let relay = Relay()
        relay.unreachable()
        let (h, _) = harness(relay: relay)
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        #expect(h.store.errorMessage?.contains("Couldn't reach") == true)
        await h.store.sync()
        #expect(h.relay.calls.count == 2)
    }

    @Test("Sign-out unregisters, forgets the choice and the saved names")
    func reset() async {
        let (h, _) = harness()
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)
        await h.store.reset()
        #expect(!h.store.isOn)
        #expect(h.relay.calls.last == "DELETE /workspaces/tea-1/devices/\(Self.tokenHex)")
        #expect(PushContent.savedNames(in: h.shared).isEmpty)
    }

    // MARK: - The workspace

    @Test("Turning a workspace on creates the webhook, enables the relay, then registers")
    func enableCreatesWebhook() async throws {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOff)
        let (h, sent) = harness(relay: relay) { method, _ in
            method == .post
                ? (201, #"{"id":"whk-new","name":"x","url":"https://relay.example.com/hooks/tea-1","secret":"s","enabled":true,"eventFilter":[]}"#)
                : (200, "[]")
        }
        _ = h.watchlist.add(id: "srv-1", ownerID: "tea-1", name: "api")
        await h.store.turnOn()
        await h.store.receivedDeviceToken(Self.token)

        #expect(await h.store.enableWorkspace(ownerID: "tea-1"))
        #expect(h.store.workspaces["tea-1"] == .on)
        let post = try #require(sent.all.first { $0.method == .post })
        let created = try #require(JSONSerialization.jsonObject(with: Data(post.body.utf8)) as? [String: Any])
        #expect(created["url"] as? String == Self.hookURL)
        #expect(created["ownerId"] as? String == "tea-1")
        #expect(Set(created["eventFilter"] as? [String] ?? []) == Set(PushContent.webhookEventTypes))
        #expect(h.relay.calls.contains("PUT /workspaces/tea-1"))
        #expect(h.relay.calls.last == "PUT /workspaces/tea-1/devices/\(Self.tokenHex)")
    }

    @Test("An existing webhook with a narrow filter is widened, not duplicated")
    func enableWidensWebhook() async throws {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOff)
        let existing = #"{"id":"whk-1","name":"mine","url":"https://relay.example.com/hooks/tea-1","secret":"s","enabled":false,"eventFilter":["server_failed"]}"#
        let (h, sent) = harness(relay: relay) { method, _ in
            switch method {
            case .get: (200, #"[{"cursor":"c","webhook":\#(existing)}]"#)
            default: (200, existing)
            }
        }
        #expect(await h.store.enableWorkspace(ownerID: "tea-1"))
        #expect(!sent.all.contains { $0.method == .post })
        let patch = try #require(sent.all.first { $0.method == .patch })
        let update = try #require(JSONSerialization.jsonObject(with: Data(patch.body.utf8)) as? [String: Any])
        #expect(update["enabled"] as? Bool == true)
        #expect(Set(update["eventFilter"] as? [String] ?? []) == Set(PushContent.webhookEventTypes))
    }

    @Test("A webhook that already sends everything is left alone")
    func enableKeepsWebhook() async {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOff)
        let existing = #"{"id":"whk-1","name":"mine","url":"https://relay.example.com/hooks/tea-1","secret":"s","enabled":true,"eventFilter":[]}"#
        let (h, sent) = harness(relay: relay) { _, _ in (200, #"[{"cursor":"c","webhook":\#(existing)}]"#) }
        #expect(await h.store.enableWorkspace(ownerID: "tea-1"))
        #expect(sent.all.allSatisfy { $0.method == .get })
    }

    @Test("A member who isn't an admin is told so, and push stays off")
    func enableNotAdmin() async {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOff)
        let (h, _) = harness(relay: relay) { method, _ in
            method == .post ? (403, #"{"message":"forbidden"}"#) : (200, "[]")
        }
        #expect(await !h.store.enableWorkspace(ownerID: "tea-1"))
        #expect(h.store.errorMessage != nil)
        #expect(!h.relay.calls.contains("PUT /workspaces/tea-1"))
        #expect(!h.store.isChangingWorkspace)
    }

    @Test("Turning a workspace off tells the relay first, then deletes only its webhook")
    func disable() async {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOn)
        let ours = #"{"id":"whk-1","name":"x","url":"https://relay.example.com/hooks/tea-1","secret":"s","enabled":true,"eventFilter":[]}"#
        let theirs = #"{"id":"whk-2","name":"y","url":"https://hooks.example.com/other","secret":"s","enabled":true,"eventFilter":[]}"#
        let (h, sent) = harness(relay: relay) { method, _ in
            method == .delete ? (204, "") : (200, #"[{"cursor":"a","webhook":\#(ours)},{"cursor":"b","webhook":\#(theirs)}]"#)
        }
        #expect(await h.store.disableWorkspace(ownerID: "tea-1"))
        #expect(h.store.workspaces["tea-1"] == .off)
        #expect(h.relay.calls.contains("DELETE /workspaces/tea-1"))
        let deleted = sent.all.filter { $0.method == .delete }.map(\.path)
        #expect(deleted.count == 1)
        #expect(deleted.first?.hasSuffix("/webhooks/whk-1") == true)
    }

    @Test("If the relay refuses, the webhook is kept")
    func disableRefused() async {
        let relay = Relay()
        relay.answer("GET /workspaces/tea-1", 200, Self.statusOn)
        relay.answer("DELETE /workspaces/tea-1", 403, #"{"message":"only a workspace admin can turn off push"}"#)
        let (h, sent) = harness(relay: relay)
        #expect(await !h.store.disableWorkspace(ownerID: "tea-1"))
        #expect(h.store.errorMessage == "Only a workspace admin can turn off push.")
        #expect(sent.all.isEmpty)
    }
}

private final class BundleMarker {}
