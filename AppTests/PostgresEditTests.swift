import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Editing and deleting a Postgres database from its screen: which plans are offered, that only
/// changed fields are sent, that a disk can't shrink, and that a deleted database stays deleted.
@MainActor
@Suite("Editing and deleting a Postgres database")
struct PostgresEditTests {
    /// A loaded store whose database is `database`, answering PATCH with `patchStatus` and DELETE
    /// with `deleteStatus`.
    private func loaded(
        _ database: String = Fixtures.postgresJSON(),
        patchStatus: Int = 200,
        deleteStatus: Int = 204
    ) async -> (PostgresDetailStore, SentRequests) {
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patchStatus == 200 ? (200, database) : (patchStatus, #"{"message":"plan not allowed"}"#)
            case .delete:
                (deleteStatus, deleteStatus == 204 ? "" : #"{"message":"nope"}"#)
            default:
                path.contains("/connection-info") ? (200, Fixtures.postgresConnectionInfo()) : (200, database)
            }
        }
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .seconds(3600))
        await store.load()
        return (store, sent)
    }

    /// The one PATCH sent, as a dictionary.
    private func patchBody(_ sent: SentRequests) throws -> NSDictionary {
        let patches = sent.all.filter { $0.method == .patch }
        try #require(patches.count == 1)
        #expect(patches[0].path.hasSuffix("/postgres/dpg-1"))
        let object = try JSONSerialization.jsonObject(with: Data(patches[0].body.utf8))
        return try #require(object as? NSDictionary)
    }

    private func edit(_ store: PostgresDetailStore) throws -> PostgresEdit {
        PostgresEdit(try #require(store.database))
    }

    // MARK: - Plans

    @Test("a current instance type is offered the other current sizes, not legacy or compute plans")
    func tieredChoices() async throws {
        let (store, _) = await loaded()
        let choices = try edit(store).planChoices.map(\.rawValue)
        #expect(choices.contains("basic_1gb"))
        #expect(choices.contains("pro_8gb"))
        #expect(choices.contains("accelerated_16gb"))
        #expect(!choices.contains("free"))
        #expect(!choices.contains("pro_plus"))
        #expect(!choices.contains("standard"))
        #expect(!choices.contains("1c-2g"))
    }

    @Test("a compute-sized plan is offered only compute-sized plans")
    func computeChoices() async throws {
        let (store, _) = await loaded(Fixtures.postgresJSON(plan: "1c-2g"))
        let choices = try edit(store).planChoices.map(\.rawValue)
        #expect(choices.contains("0.1c-256mb"))
        #expect(choices.contains("128c-1024g"))
        #expect(!choices.contains("basic_1gb"))
    }

    @Test("free, legacy and custom plans get no picker", arguments: ["free", "starter", "pro", "pro_plus", "custom"])
    func noChoices(plan: String) async throws {
        let (store, _) = await loaded(Fixtures.postgresJSON(plan: plan))
        #expect(try edit(store).planChoices.isEmpty)
    }

    // MARK: - Request bodies

    @Test("only the changed fields are sent")
    func sendsOnlyChanges() async throws {
        let (store, sent) = await loaded(Fixtures.postgresJSON(diskAutoscaling: false))
        var draft = try edit(store)
        draft.fields.name = "  renamed  "
        draft.fields.plan = .pro4gb
        #expect(await store.save(draft) == nil)

        let body = try patchBody(sent)
        #expect(body["name"] as? String == "renamed")
        #expect(body["plan"] as? String == "pro_4gb")
        #expect(body["diskSizeGB"] == nil)
        #expect(body.count == 2)
    }

    @Test("growing the disk sends only the new size")
    func growsDisk() async throws {
        let (store, sent) = await loaded(Fixtures.postgresJSON(diskSizeGB: 10, diskAutoscaling: false))
        var draft = try edit(store)
        #expect(draft.canEditDisk)
        draft.fields.diskSizeGB = 15
        #expect(await store.save(draft) == nil)

        let body = try patchBody(sent)
        #expect(body["diskSizeGB"] as? Int == 15)
        #expect(body.count == 1)
    }

    @Test("a smaller disk is refused before anything is sent")
    func refusesShrink() async throws {
        let (store, sent) = await loaded(Fixtures.postgresJSON(diskSizeGB: 10, diskAutoscaling: false))
        var draft = try edit(store)
        draft.fields.diskSizeGB = 5
        #expect(draft.problem != nil)
        #expect(await store.save(draft) != nil)
        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("a disk size that isn't a multiple of 5 GB is refused before anything is sent")
    func refusesUnevenDisk() async throws {
        let (store, sent) = await loaded(Fixtures.postgresJSON(diskSizeGB: 10, diskAutoscaling: false))
        var draft = try edit(store)
        draft.fields.diskSizeGB = 11
        #expect(draft.problem != nil)
        #expect(await store.save(draft) != nil)
        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("a disk that isn't on a multiple of 5 GB steps onto one, and never below its size")
    func unevenDiskSteps() async throws {
        let (store, sent) = await loaded(Fixtures.postgresJSON(diskSizeGB: 1, diskAutoscaling: false))
        var draft = try edit(store)
        draft.shrinkDisk()
        #expect(draft.shownDiskSizeGB == 1)
        draft.growDisk()
        #expect(draft.shownDiskSizeGB == 5)
        draft.growDisk()
        #expect(draft.shownDiskSizeGB == 10)
        draft.shrinkDisk()
        #expect(draft.shownDiskSizeGB == 5)
        draft.shrinkDisk()
        #expect(draft.shownDiskSizeGB == 1)
        #expect(!draft.hasChanges)

        draft.growDisk()
        #expect(draft.problem == nil)
        #expect(await store.save(draft) == nil)
        #expect(try patchBody(sent)["diskSizeGB"] as? Int == 5)
    }

    @Test("an autoscaled disk can't be edited")
    func autoscaledDisk() async throws {
        let (store, _) = await loaded(Fixtures.postgresJSON(diskAutoscaling: true))
        let draft = try edit(store)
        #expect(!draft.canEditDisk)
        #expect(draft.isDiskAutoscalingEnabled)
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
        #expect(store.database?.name == "db")
        #expect(store.actionResult == nil)
    }

    @Test("a failed save reloads, so a part Render applied anyway shows on the screen")
    func failedSaveReloads() async throws {
        // Render answers the PATCH with an error but has already applied the rename.
        let renamed = LockedFlag()
        let (client, _) = recordingClient { method, path in
            switch method {
            case .patch:
                renamed.value = true
                return (400, #"{"message":"Database disk size must be a multiple of 5 GB."}"#)
            default:
                if path.contains("/connection-info") { return (200, Fixtures.postgresConnectionInfo()) }
                return (200, Fixtures.postgresJSON(name: renamed.value ? "renamed" : "db", diskAutoscaling: false))
            }
        }
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .seconds(3600))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        draft.fields.diskSizeGB = 15

        #expect(await store.save(draft) != nil)
        #expect(store.database?.name == "renamed")

        // The sheet rebases its draft on what Render kept: the rename is no longer a change, the
        // disk still is, and changing the name back now sends it.
        var next = draft.rebased(onto: try #require(store.database))
        #expect(next.original.name == "renamed")
        #expect(next.fields.diskSizeGB == 15)
        #expect(next.requestBody?.name == nil)
        next.fields.name = "db"
        #expect(next.requestBody?.name == "db")
    }

    @Test("a rebased draft takes reloaded values for fields it didn't change, and the new disk floor")
    func rebaseAdoptsUntouchedFields() async throws {
        let (store, _) = await loaded(Fixtures.postgresJSON(diskSizeGB: 10, diskAutoscaling: false))
        var draft = try edit(store)
        draft.fields.name = "renamed"
        draft.growDisk()
        #expect(draft.fields.diskSizeGB == 15)

        // Meanwhile Render grew the disk past the draft's size.
        let (reloaded, _) = await loaded(Fixtures.postgresJSON(name: "db", diskSizeGB: 20, diskAutoscaling: false))
        let next = draft.rebased(onto: try #require(reloaded.database))
        #expect(next.fields.name == "renamed")
        #expect(next.original.diskSizeGB == 20)
        #expect(next.fields.diskSizeGB == 20)
        #expect(next.requestBody?.diskSizeGB == nil)
    }

    @Test("a failed save that left the database changing starts polling it")
    func failedSavePolls() async throws {
        // Render rejects the PATCH, but what it did apply has the database updating.
        let patched = LockedFlag()
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patched.value = true
                return (400, #"{"message":"Database disk size must be a multiple of 5 GB."}"#)
            default:
                if path.contains("/connection-info") { return (200, Fixtures.postgresConnectionInfo()) }
                return (200, Fixtures.postgresJSON(status: patched.value ? "updating_instance" : "available"))
            }
        }
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .milliseconds(20))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        #expect(await store.save(draft) != nil)
        defer { store.stopPolling() }

        let detailGets = { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/postgres/dpg-1") }.count }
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
    ) async throws -> (PostgresDetailStore, () -> Int) {
        let patched = LockedFlag(), afterPatch = LockedCounter()
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patched.value = true
                return (200, Fixtures.postgresJSON())
            default:
                if path.contains("/connection-info") { return (200, Fixtures.postgresConnectionInfo()) }
                guard patched.value else { return (200, Fixtures.postgresJSON()) }
                let index = min(afterPatch.next(), statuses.count - 1)
                return (200, Fixtures.postgresJSON(status: statuses[index]))
            }
        }
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .milliseconds(20))
        await store.load()
        var draft = try edit(store)
        draft.fields.name = "renamed"
        #expect(await store.save(draft) == nil)
        let detailGets = { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/postgres/dpg-1") }.count }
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
        #expect(store.database?.status == .available)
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
        #expect(store.database?.status == .available)
    }

    @Test("after a restart, an instance that stays unavailable stops the checking eventually")
    func restartStuckUnavailableEnds() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available", "config_restart", "unavailable"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, the poll that sees the restart, then the recovery window.
        #expect(total == 3 + PostgresDetailStore.recoveryPolls)
        #expect(store.database?.status == .unavailable)
    }

    @Test("a save whose own reload sees the restart stops checking once it's available")
    func saveReloadSeesRestart() async throws {
        let (store, detailGets) = try await savedWithStatuses(["config_restart", "available"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload (restarting), then one poll that sees it available.
        #expect(total == 3)
        #expect(store.database?.status == .available)
    }

    @Test("a screen opened mid-restart waits out a brief unavailable")
    func openedMidRestart() async throws {
        let statuses = ["config_restart", "unavailable", "unavailable", "available"]
        let gets = LockedCounter()
        let (client, sent) = recordingClient { _, path in
            if path.contains("/connection-info") { return (200, Fixtures.postgresConnectionInfo()) }
            let index = min(gets.next(), statuses.count - 1)
            return (200, Fixtures.postgresJSON(status: statuses[index]))
        }
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .milliseconds(20))
        defer { store.stopPolling() }
        await store.load()
        let total = try await settled { sent.all.filter { $0.method == .get && $0.path.hasSuffix("/postgres/dpg-1") }.count }
        #expect(total == statuses.count)
        #expect(store.database?.status == .available)
    }

    @Test("a save whose status never changes stops checking after the window")
    func saveWindowEnds() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available"])
        defer { store.stopPolling() }
        let total = try await settled(detailGets)
        // load, the save's reload, then one poll for each step of the window.
        #expect(total == 2 + PostgresDetailStore.settlePolls)
    }

    @Test("leaving the screen during the window stops checking")
    func stopPollingEndsWindow() async throws {
        let (store, detailGets) = try await savedWithStatuses(["available"])
        store.stopPolling()
        let total = try await settled(detailGets)
        #expect(total == 2)
        // Coming back doesn't reopen the window for a settled database.
        await store.refresh()
        #expect(try await settled(detailGets) == 3)
    }

    // MARK: - Delete

    @Test("a delete marks the database deleted, and it never loads again")
    func deleteSucceeds() async throws {
        let (store, sent) = await loaded()
        #expect(await store.delete())
        #expect(store.isDeleted)
        let before = sent.all.count
        await store.load()
        await store.refresh()
        #expect(sent.all.count == before)
    }

    @Test("a database that's already gone counts as deleted")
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
        let database = Fixtures.postgresJSON()
        let transport = StubTransport { request, _, _ in
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            let path = request.path ?? ""
            if request.method == .delete { return (HTTPResponse(status: .noContent), nil) }
            if path.contains("/connection-info") { return (response, HTTPBody(Fixtures.postgresConnectionInfo())) }
            if holding.value {
                // The held reload comes back as the database is by then: gone.
                await gate.hold()
                response.status = .notFound
                return (response, HTTPBody(#"{"message":"postgres not found"}"#))
            }
            return (response, HTTPBody(database))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = PostgresDetailStore(client: client, postgresID: "dpg-1", pollInterval: .seconds(3600))
        await store.load()
        holding.value = true

        let reload = Task { await store.refresh() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete())
        await gate.open()
        await reload.value

        #expect(store.isDeleted)
        #expect(store.errorMessage == nil)
        #expect(store.database?.name == "db")
    }
}
