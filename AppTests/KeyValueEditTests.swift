import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Editing and deleting a Key Value instance from its screen: which plans are offered, that only
/// changed fields are sent, and that a deleted instance stays deleted.
@MainActor
@Suite("Editing and deleting a Key Value instance")
struct KeyValueEditTests {
    /// A loaded store whose instance is `instance`, answering PATCH with `patchStatus` and DELETE
    /// with `deleteStatus`.
    private func loaded(
        _ instance: String = Fixtures.keyValueJSON(),
        patchStatus: Int = 200,
        deleteStatus: Int = 204
    ) async -> (KeyValueDetailStore, SentRequests) {
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patchStatus == 200 ? (200, instance) : (patchStatus, #"{"message":"plan not allowed"}"#)
            case .delete:
                (deleteStatus, deleteStatus == 204 ? "" : #"{"message":"nope"}"#)
            default:
                path.contains("/connection-info") ? (200, Fixtures.keyValueConnectionInfo) : (200, instance)
            }
        }
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .seconds(3600))
        await store.load()
        return (store, sent)
    }

    /// The one PATCH sent, as a dictionary.
    private func patchBody(_ sent: SentRequests) throws -> NSDictionary {
        let patches = sent.all.filter { $0.method == .patch }
        try #require(patches.count == 1)
        #expect(patches[0].path.hasSuffix("/key-value/red-1"))
        let object = try JSONSerialization.jsonObject(with: Data(patches[0].body.utf8))
        return try #require(object as? NSDictionary)
    }

    private func edit(_ store: KeyValueDetailStore) throws -> KeyValueEdit {
        KeyValueEdit(try #require(store.instance))
    }

    // MARK: - Plans

    @Test("a named plan is offered the other named plans, not memory-sized or free ones")
    func namedChoices() async throws {
        let (store, _) = await loaded()
        let choices = try edit(store).planChoices.map(\.rawValue)
        #expect(choices == ["starter", "standard", "pro", "pro_plus"])
    }

    @Test("a memory-sized plan is offered only memory-sized plans")
    func sizedChoices() async throws {
        let (store, _) = await loaded(Fixtures.keyValueJSON(plan: "1g"))
        let choices = try edit(store).planChoices.map(\.rawValue)
        #expect(choices == ["256mb", "1g", "5g", "10g", "20g", "40g"])
    }

    @Test("free and custom plans get no picker", arguments: ["free", "custom"])
    func noChoices(plan: String) async throws {
        let (store, _) = await loaded(Fixtures.keyValueJSON(plan: plan))
        #expect(try edit(store).planChoices.isEmpty)
    }

    // MARK: - Request bodies

    @Test("only the changed fields are sent")
    func sendsOnlyChanges() async throws {
        let (store, sent) = await loaded()
        var draft = try edit(store)
        draft.fields.name = "  renamed  "
        draft.fields.plan = .standard
        #expect(await store.save(draft) == nil)

        let body = try patchBody(sent)
        #expect(body["name"] as? String == "renamed")
        #expect(body["plan"] as? String == "standard")
        #expect(body["maxmemoryPolicy"] == nil)
        #expect(body.count == 2)
    }

    @Test("changing the eviction policy sends only the policy")
    func sendsPolicy() async throws {
        let (store, sent) = await loaded()
        var draft = try edit(store)
        #expect(draft.original.policy == .allkeysLru)
        draft.fields.policy = .noeviction
        #expect(await store.save(draft) == nil)

        let body = try patchBody(sent)
        #expect(body["maxmemoryPolicy"] as? String == "noeviction")
        #expect(body.count == 1)
    }

    @Test("an instance with no reported policy sends none until one is picked")
    func unknownPolicy() async throws {
        let (store, _) = await loaded(Fixtures.keyValueJSON(maxmemoryPolicy: nil))
        var draft = try edit(store)
        #expect(draft.original.policy == nil)
        draft.fields.name = "renamed"
        #expect(draft.requestBody?.maxmemoryPolicy == nil)
        draft.fields.policy = .volatileTtl
        #expect(draft.requestBody?.maxmemoryPolicy == .volatileTtl)
    }

    @Test("a blank name is refused before anything is sent")
    func refusesBlankName() async throws {
        let (store, sent) = await loaded()
        var draft = try edit(store)
        draft.fields.name = "   "
        #expect(await store.save(draft) != nil)
        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("an untouched draft sends nothing")
    func untouchedSendsNothing() async throws {
        let (store, sent) = await loaded()
        #expect(await store.save(try edit(store)) == nil)
        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("a failed save returns Render's message and changes nothing")
    func failedSave() async throws {
        let (store, _) = await loaded(patchStatus: 400)
        var draft = try edit(store)
        draft.fields.name = "renamed"
        let message = await store.save(draft)
        #expect(message?.localizedCaseInsensitiveContains("plan not allowed") == true)
        #expect(store.instance?.name == "cache")
        #expect(store.actionResult == nil)
    }

    @Test("a failed save reloads, and the rebased draft treats what Render kept as the baseline")
    func failedSaveReloads() async throws {
        // Render answers the PATCH with an error but has already applied the rename.
        let renamed = LockedFlag()
        let (client, _) = recordingClient { method, path in
            switch method {
            case .patch:
                renamed.value = true
                return (400, #"{"message":"plan not allowed"}"#)
            default:
                if path.contains("/connection-info") { return (200, Fixtures.keyValueConnectionInfo) }
                return (200, Fixtures.keyValueJSON(name: renamed.value ? "renamed" : "cache"))
            }
        }
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .seconds(3600))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        draft.fields.plan = .pro

        #expect(await store.save(draft) != nil)
        #expect(store.instance?.name == "renamed")

        var next = draft.rebased(onto: try #require(store.instance))
        #expect(next.original.name == "renamed")
        #expect(next.fields.plan == .pro)
        #expect(next.requestBody?.name == nil)
        next.fields.name = "cache"
        #expect(next.requestBody?.name == "cache")
    }

    @Test("a rebased draft takes reloaded values for fields it didn't change")
    func rebaseAdoptsUntouchedFields() async throws {
        let (store, _) = await loaded()
        var draft = try edit(store)
        draft.fields.name = "renamed"

        // Meanwhile the policy changed in the dashboard.
        let (reloaded, _) = await loaded(Fixtures.keyValueJSON(maxmemoryPolicy: "noeviction"))
        let next = draft.rebased(onto: try #require(reloaded.instance))
        #expect(next.fields.name == "renamed")
        #expect(next.fields.policy == .noeviction)
        #expect(next.requestBody?.maxmemoryPolicy == nil)
    }

    @Test("a failed save that left the instance changing starts polling it")
    func failedSavePolls() async throws {
        let patched = LockedFlag()
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patched.value = true
                return (400, #"{"message":"plan not allowed"}"#)
            default:
                if path.contains("/connection-info") { return (200, Fixtures.keyValueConnectionInfo) }
                return (200, Fixtures.keyValueJSON(status: patched.value ? "updating_instance" : "available"))
            }
        }
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .milliseconds(20))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        #expect(await store.save(draft) != nil)
        defer { store.stopPolling() }

        let detailGets = { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/key-value/red-1") }.count }
        let afterSave = detailGets()
        let deadline = ContinuousClock.now + .seconds(5)
        while detailGets() == afterSave, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(detailGets() > afterSave)
    }

    // MARK: - Checking after a save

    /// A store polling every 20 ms whose detail GETs after the PATCH answer `statuses` in order,
    /// then the last one forever. Returns it saved with a rename, and a count of detail GETs.
    private func savedWithStatuses(
        _ statuses: [String]
    ) async throws -> (KeyValueDetailStore, () -> Int) {
        let patched = LockedFlag(), afterPatch = LockedCounter()
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patched.value = true
                return (200, Fixtures.keyValueJSON())
            default:
                if path.contains("/connection-info") { return (200, Fixtures.keyValueConnectionInfo) }
                guard patched.value else { return (200, Fixtures.keyValueJSON()) }
                let index = min(afterPatch.next(), statuses.count - 1)
                return (200, Fixtures.keyValueJSON(status: statuses[index]))
            }
        }
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .milliseconds(20))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        #expect(await store.save(draft) == nil)
        let detailGets = { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/key-value/red-1") }.count }
        return (store, detailGets)
    }

    /// Waits until `count` stops changing for a while (polling has stopped), or gives up.
    private func settled(_ count: () -> Int) async throws -> Int {
        var last = count(), quietSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            let now = count()
            if now != last {
                last = now
                quietSince = ContinuousClock.now
            } else if ContinuousClock.now - quietSince > .milliseconds(300) {
                break
            }
        }
        return last
    }

    @Test("a save keeps checking, catches a restart that starts late, and stops once it settles")
    func saveCatchesLateRestart() async throws {
        // Seen live: `available` on the reload right after the save, `config_restart` moments later.
        let (store, detailGets) = try await savedWithStatuses(["available", "config_restart", "available"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, the poll that sees the restart, the poll that sees it settle —
        // and no more, because `available` after a restart ends the checking.
        #expect(total == 4)
        #expect(store.instance?.status == .available)
    }

    @Test("after a restart, a brief unavailable doesn't stop the checking")
    func restartPassesThroughUnavailable() async throws {
        // Seen live: a Key Value restart reported `unavailable` before `available` again.
        let (store, detailGets) = try await savedWithStatuses(
            ["available", "config_restart", "unavailable", "unavailable", "available"]
        )
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, then one poll for each status after it, ending on `available`.
        #expect(total == 6)
        #expect(store.instance?.status == .available)
    }

    @Test("after a restart, an instance that stays unavailable stops the checking eventually")
    func restartStuckUnavailableEnds() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available", "config_restart", "unavailable"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, the poll that sees the restart, then the recovery window.
        #expect(total == 3 + KeyValueDetailStore.recoveryPolls)
        #expect(store.instance?.status == .unavailable)
    }

    @Test("a save whose own reload sees the restart stops checking once it's available")
    func saveReloadSeesRestart() async throws {
        let (store, detailGets) = try await savedWithStatuses(["config_restart", "available"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload (restarting), then one poll that sees it available.
        #expect(total == 3)
        #expect(store.instance?.status == .available)
    }

    @Test("a screen opened mid-restart waits out a brief unavailable")
    func openedMidRestart() async throws {
        let statuses = ["config_restart", "unavailable", "unavailable", "available"]
        let gets = LockedCounter()
        let (client, sent) = recordingClient { _, path in
            if path.contains("/connection-info") { return (200, Fixtures.keyValueConnectionInfo) }
            let index = min(gets.next(), statuses.count - 1)
            return (200, Fixtures.keyValueJSON(status: statuses[index]))
        }
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .milliseconds(20))
        defer { store.stopPolling() }
        await store.load()
        let total = try await settled { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/key-value/red-1") }.count }
        #expect(total == statuses.count)
        #expect(store.instance?.status == .available)
    }

    @Test("a save whose status never changes stops checking after the window")
    func saveWindowEnds() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, then one poll for each step of the window.
        #expect(total == 2 + KeyValueDetailStore.settlePolls)
    }

    @Test("leaving the screen during the window stops checking")
    func stopPollingEndsWindow() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available"])
        store.stopPolling()
        let total = try await settled(detailGets)
        #expect(total == 2)
        // Coming back doesn't reopen the window for a settled instance.
        await store.refresh()
        #expect(try await settled(detailGets) == 3)
    }

    // MARK: - Delete

    @Test("a delete marks the instance deleted, and it never loads again")
    func deleteSucceeds() async throws {
        let (store, sent) = await loaded()
        #expect(await store.delete())
        #expect(store.isDeleted)
        #expect(sent.all.contains { $0.method == .delete && $0.path.hasSuffix("/key-value/red-1") })
        let before = sent.all.count
        await store.load()
        await store.refresh()
        #expect(sent.all.count == before)
    }

    @Test("an instance that's already gone counts as deleted")
    func alreadyDeleted() async throws {
        let (store, _) = await loaded(deleteStatus: 404)
        #expect(await store.delete())
        #expect(store.isDeleted)
    }

    @Test("a failed delete keeps the screen and reports the error")
    func failedDelete() async throws {
        let (store, _) = await loaded(deleteStatus: 500)
        #expect(await store.delete() == false)
        #expect(!store.isDeleted)
        #expect(store.actionResult?.isFailure == true)
    }

    @Test("a reload already loading when the delete lands changes nothing")
    func reloadAfterDeleteIsDropped() async throws {
        let gate = LoadGate(), holding = LockedFlag()
        let instance = Fixtures.keyValueJSON()
        let transport = StubTransport { request, _, _ in
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            let path = request.path ?? ""
            if request.method == .delete { return (HTTPResponse(status: .noContent), nil) }
            if path.contains("/connection-info") { return (response, HTTPBody(Fixtures.keyValueConnectionInfo)) }
            if holding.value {
                await gate.hold()
                response.status = .notFound
                return (response, HTTPBody(#"{"message":"key value not found"}"#))
            }
            return (response, HTTPBody(instance))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = KeyValueDetailStore(client: client, keyValueID: "red-1", pollInterval: .seconds(3600))
        await store.load()
        holding.value = true

        let reload = Task { await store.refresh() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete())
        await gate.open()
        await reload.value

        #expect(store.isDeleted)
        #expect(store.errorMessage == nil)
        #expect(store.instance?.name == "cache")
    }
}
