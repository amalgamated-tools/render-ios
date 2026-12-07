import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Sandboxes: the list and groups, a sandbox with its executions, suspend, terminate and stopping
/// an execution, and a group's snapshots and builds with deleting them.
@MainActor
@Suite("Sandboxes")
struct SandboxStoresTests {
    // MARK: Fixtures

    nonisolated static func sandboxFields(id: String = "sbx-1", name: String? = "box", status: String = "running",
                                          createdAt: String = "2026-11-21T10:00:00Z") -> String {
        let name = name.map { #""name":"\#($0)","# } ?? ""
        return #""id":"\#(id)",\#(name)"sandboxGroupId":"sbg-1","status":"\#(status)","plan":"starter","networkPolicy":{"type":"allow-list","rules":[{"domain":"example.com"}]},"region":"oregon","timeoutSeconds":1800,"idleTimeoutSeconds":0,"createdAt":"\#(createdAt)""#
    }

    nonisolated static func sandboxEntry(id: String, status: String = "running", createdAt: String) -> String {
        #"{"sandbox":{\#(sandboxFields(id: id, name: id, status: status, createdAt: createdAt))},"cursor":"c-\#(id)"}"#
    }

    nonisolated static func sandbox(status: String) -> String {
        "{" + sandboxFields(status: status) + "}"
    }

    nonisolated static func group(id: String, name: String, isDefault: Bool = false) -> String {
        #"{"sandboxGroup":{"id":"\#(id)","ownerId":"tea-1","name":"\#(name)","region":"oregon","isDefault":\#(isDefault),"concurrencyLimit":10,"createdAt":"2026-11-13T10:00:00Z","updatedAt":"2026-11-13T10:00:00Z"},"cursor":"c-\#(id)"}"#
    }

    nonisolated static func execution(id: String, stoppedAt: String? = nil, exitCode: Int? = nil,
                                      type: String = "runs", operation: String = "sync") -> String {
        #"{"execution":\#(executionObject(id: id, stoppedAt: stoppedAt, exitCode: exitCode, type: type, operation: operation)),"cursor":"c-\#(id)"}"#
    }

    /// One execution as `GET /sandboxes/{id}/execs/{execId}` returns it, without the list envelope.
    nonisolated static func executionObject(id: String, stoppedAt: String? = nil, exitCode: Int? = nil,
                                            type: String = "runs", operation: String = "sync") -> String {
        let stopped = stoppedAt.map { #","stoppedAt":"\#($0)""# } ?? ""
        let exit = exitCode.map { #","exitCode":\#($0)"# } ?? ""
        return #"{"id":"\#(id)","sandboxId":"sbx-1","type":"\#(type)","operation":"\#(operation)","command":"sleep 60","userId":"usr-1","startedAt":"2026-11-21T10:00:00Z"\#(stopped)\#(exit)}"#
    }

    nonisolated static func snapshot(id: String, status: String = "available", requestedAt: String) -> String {
        #"{"snapshot":{"id":"\#(id)","sandboxGroupId":"sbg-1","sourceSandboxId":"sbx-1","kind":"filesystem","status":"\#(status)","plan":"starter","requestedAt":"\#(requestedAt)","expiresAt":"2026-12-21T10:00:00Z","sizeBytes":1048576},"cursor":"c-\#(id)"}"#
    }

    nonisolated static func build(id: String, status: String = "succeeded", createdAt: String) -> String {
        #"{"build":{"id":"\#(id)","sandboxGroupId":"sbg-1","name":"img","source":{"repository":"docker.io/library","image":"python","reference":"3.12"},"sourceDigest":"sha256:abc","status":"\#(status)","createdAt":"\#(createdAt)"},"cursor":"c-\#(id)"}"#
    }

    private nonisolated static func list(_ items: [String]) -> String { "[" + items.joined(separator: ",") + "]" }

    /// Like `methodRouted`, but the route can suspend, so a test can hold a request in flight.
    private nonisolated static func asyncRouted(
        _ route: @escaping @Sendable (HTTPRequest.Method, String) async -> (status: Int, body: String)
    ) -> RenderClient {
        let transport = StubTransport { request, _, _ in
            let answer = await route(request.method, request.path ?? "")
            var response = HTTPResponse(status: .init(code: answer.status))
            response.headerFields = [.contentType: "application/json"]
            return (response, answer.body.isEmpty ? nil : HTTPBody(answer.body))
        }
        return RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private nonisolated static func plainPath(_ path: String) -> String {
        String(path.split(separator: "?", maxSplits: 1).first ?? "")
    }

    // MARK: The list

    @Test("sandboxes sort newest first, groups default first, and new statuses still decode")
    func listSortsAndToleratesNewValues() async throws {
        let sandboxes = Self.list([
            Self.sandboxEntry(id: "sbx-old", createdAt: "2026-11-20T10:00:00Z"),
            Self.sandboxEntry(id: "sbx-new", status: "hibernating", createdAt: "2026-11-21T10:00:00Z"),
        ])
        let groups = Self.list([Self.group(id: "sbg-2", name: "alpha"), Self.group(id: "sbg-1", name: "zeta", isDefault: true)])
        let (client, transport) = methodRouted { _, path in
            path.hasPrefix("/sandbox-groups") ? (200, groups) : (200, sandboxes)
        }
        let store = SandboxesStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.groupsErrorMessage == nil)
        #expect(store.sandboxes.map(\.id) == ["sbx-new", "sbx-old"])
        #expect(store.sandboxes.first?.status == "hibernating")
        #expect(store.groups.map(\.name) == ["zeta", "alpha"])
        #expect(store.group(for: store.sandboxes[0])?.name == "zeta")
        let listPath = try #require(transport.requests.compactMap(\.path).first { $0.hasPrefix("/sandboxes") })
        #expect(listPath.contains("ownerId=tea-1"))
        #expect(!listPath.contains("status="))
    }

    @Test("showing terminated sandboxes asks Render for them and clears the active list")
    func terminatedFilter() async throws {
        let (client, transport) = methodRouted { _, path in
            if path.hasPrefix("/sandbox-groups") { return (200, "[]") }
            let status = path.contains("status=terminated") ? "terminated" : "running"
            return (200, Self.list([Self.sandboxEntry(id: "sbx-\(status)", status: status, createdAt: "2026-11-21T10:00:00Z")]))
        }
        let store = SandboxesStore(client: client, ownerID: "tea-1")
        await store.load()
        #expect(store.sandboxes.map(\.id) == ["sbx-running"])

        store.showsTerminated = true
        #expect(store.sandboxes.isEmpty)
        #expect(!store.hasLoaded)
        await store.load()

        #expect(store.sandboxes.map(\.id) == ["sbx-terminated"])
        #expect(transport.requests.compactMap(\.path).contains { $0.hasPrefix("/sandboxes") && $0.contains("status=terminated") })
    }

    @Test("groups failing to load don't hide the sandboxes")
    func groupsFailOnTheirOwn() async {
        let (client, _) = methodRouted { _, path in
            path.hasPrefix("/sandbox-groups")
                ? (500, #"{"message":"boom"}"#)
                : (200, Self.list([Self.sandboxEntry(id: "sbx-1", createdAt: "2026-11-21T10:00:00Z")]))
        }
        let store = SandboxesStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.sandboxes.map(\.id) == ["sbx-1"])
        #expect(store.errorMessage == nil)
        #expect(store.groupsErrorMessage != nil)
    }

    @Test("a sandbox terminated on its screen drops out of the active list")
    func replaceDropsTerminated() async throws {
        let (client, _) = methodRouted { _, path in
            path.hasPrefix("/sandbox-groups")
                ? (200, "[]")
                : (200, Self.list([Self.sandboxEntry(id: "sbx-1", createdAt: "2026-11-21T10:00:00Z"),
                                   Self.sandboxEntry(id: "sbx-2", createdAt: "2026-11-20T10:00:00Z")]))
        }
        let store = SandboxesStore(client: client, ownerID: "tea-1")
        await store.load()
        let first = try #require(store.sandboxes.first)

        store.replace(Sandbox(id: first.id, name: first.name, groupID: first.groupID, status: "suspended",
                              plan: first.plan, region: first.region, networkPolicy: first.networkPolicy,
                              allowedDomains: [], timeoutSeconds: 1800, idleTimeoutSeconds: 0,
                              createdAt: first.createdAt, terminatedAt: nil))
        #expect(store.sandboxes.first?.status == "suspended")

        store.replace(Sandbox(id: first.id, name: first.name, groupID: first.groupID, status: "terminated",
                              plan: first.plan, region: first.region, networkPolicy: first.networkPolicy,
                              allowedDomains: [], timeoutSeconds: 1800, idleTimeoutSeconds: 0,
                              createdAt: first.createdAt, terminatedAt: .now))
        #expect(store.sandboxes.map(\.id) == ["sbx-2"])
    }

    // MARK: A sandbox

    @Test("the details and executions load together, and Render's optional fields may be missing")
    func detailLoads() async throws {
        let executions = Self.list([
            Self.execution(id: "exe-2"),
            Self.execution(id: "exe-1", stoppedAt: "2026-11-21T10:01:00Z"),
            Self.execution(id: "exe-0", stoppedAt: "2026-11-21T10:00:01Z", exitCode: 0, type: "files", operation: "upload"),
        ])
        let (client, transport) = methodRouted { _, path in
            path.hasPrefix("/sandboxes/sbx-1/execs") ? (200, executions) : (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")

        await store.load()

        let sandbox = try #require(store.sandbox)
        #expect(sandbox.plan == "starter")
        #expect(sandbox.networkPolicy == "allow-list")
        #expect(sandbox.allowedDomains == ["example.com"])
        #expect(store.executions.map(\.id) == ["exe-2", "exe-1", "exe-0"])
        #expect(store.executions[0].isRunning)
        // Render sends no exit code for a stopped command.
        #expect(!store.executions[1].isRunning)
        #expect(store.executions[1].exitCode == nil)
        #expect(SandboxDisplay.executionKind(store.executions[2]) == "File upload")
        #expect(transport.requests.compactMap(\.path).allSatisfy { $0.contains("ownerId=tea-1") })
    }

    @Test("an execution list failure shows on its own")
    func executionsFailOnTheirOwn() async {
        let (client, _) = methodRouted { _, path in
            path.hasPrefix("/sandboxes/sbx-1/execs") ? (500, #"{"message":"boom"}"#) : (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")

        await store.load()

        #expect(store.sandbox != nil)
        #expect(store.errorMessage == nil)
        #expect(store.executionsErrorMessage != nil)
        #expect(store.hasLoadedExecutions)
    }

    @Test("suspend posts to Render, then keeps checking until the sandbox settles")
    func suspendPollsUntilSettled() async throws {
        let detailGets = LockedCounter()
        let (client, transport) = methodRouted { method, path in
            if method == .post { return (202, "") }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            let statuses = ["running", "suspending", "suspending", "suspended"]
            let index = min(detailGets.next(), statuses.count - 1)
            return (200, Self.sandbox(status: statuses[index]))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1", pollInterval: .milliseconds(20))
        await store.load()

        let result = await store.suspend()

        #expect(result?.status == "suspending")
        #expect(store.actionResult?.isFailure == false)
        let post = try #require(transport.requests.first { $0.method == .post })
        #expect(Self.plainPath(post.path ?? "") == "/sandboxes/sbx-1/suspend")
        #expect(post.path?.contains("ownerId=tea-1") == true)

        try await waitUntil { store.sandbox?.status == "suspended" }
        try await Task.sleep(for: .milliseconds(150))
        #expect(detailGets.value == 4)
        store.stopPolling()
    }

    @Test("suspend is offered only for a running sandbox")
    func suspendOnlyWhenRunning() async {
        let (client, transport) = methodRouted { _, path in
            path.hasPrefix("/sandboxes/sbx-1/execs") ? (200, "[]") : (200, Self.sandbox(status: "suspended"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()

        #expect(await store.suspend() == nil)
        #expect(!transport.requests.contains { $0.method == .post })
    }

    @Test("terminate posts to Render and shows the terminated sandbox")
    func terminate() async throws {
        let terminated = LockedFlag()
        let (client, transport) = methodRouted { method, path in
            if method == .post { terminated.value = true; return (204, "") }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            return (200, Self.sandbox(status: terminated.value ? "terminated" : "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()

        let result = await store.terminate()

        #expect(result?.isTerminated == true)
        #expect(store.actionResult?.message == "Terminated.")
        let post = try #require(transport.requests.first { $0.method == .post })
        #expect(Self.plainPath(post.path ?? "") == "/sandboxes/sbx-1/terminate")
    }

    @Test("a failed terminate reports Render's error and reloads")
    func terminateFails() async {
        let detailGets = LockedCounter()
        let (client, _) = methodRouted { method, path in
            if method == .post { return (409, #"{"message":"sandbox is busy"}"#) }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            _ = detailGets.next()
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()

        let result = await store.terminate()

        #expect(result == nil)
        #expect(store.actionResult?.isFailure == true)
        #expect(store.actionResult?.message.contains("Sandbox is busy") == true)
        #expect(!store.isSaving)
        #expect(detailGets.value == 2)
    }

    @Test("a load that overlaps a write can't put back the sandbox from before it")
    func loadDuringWriteIsDropped() async throws {
        let gate = LoadGate()
        let detailGets = LockedCounter()
        let client = Self.asyncRouted { method, path in
            if method == .post { return (204, "") }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            // The second GET is the overlapping refresh, held until the terminate is done.
            if detailGets.next() == 1 { await gate.hold(); return (200, Self.sandbox(status: "running")) }
            return (200, Self.sandbox(status: detailGets.value > 2 ? "terminated" : "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()

        let refresh = Task { await store.load() }
        await gate.waitUntilEntered(count: 1)
        await store.terminate()
        #expect(store.sandbox?.isTerminated == true)
        await gate.open()
        await refresh.value

        #expect(store.sandbox?.isTerminated == true)
    }

    @Test("stopping an execution posts to Render and reloads the list and the execution")
    func stopExecution() async throws {
        let stopped = LockedFlag()
        let (client, transport) = methodRouted { method, path in
            if method == .post { stopped.value = true; return (204, "") }
            if Self.plainPath(path) == "/sandboxes/sbx-1/execs/exe-1" {
                return (200, stopped.value ? Self.executionObject(id: "exe-1", stoppedAt: "2026-11-21T10:01:00Z")
                                           : Self.executionObject(id: "exe-1"))
            }
            if path.hasPrefix("/sandboxes/sbx-1/execs") {
                return (200, Self.list([stopped.value ? Self.execution(id: "exe-1", stoppedAt: "2026-11-21T10:01:00Z") : Self.execution(id: "exe-1")]))
            }
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()
        let execution = try #require(store.executions.first)

        await store.stop(execution)

        #expect(store.executions.first?.isRunning == false)
        #expect(store.openedExecutions["exe-1"]?.isRunning == false)
        #expect(store.executionErrorMessages["exe-1"] == nil)
        #expect(store.actionResult?.message == "Stopped.")
        #expect(store.stoppingExecutionID == nil)
        let post = try #require(transport.requests.first { $0.method == .post })
        #expect(Self.plainPath(post.path ?? "") == "/sandboxes/sbx-1/execs/exe-1/stop")
        #expect(post.path?.contains("ownerId=tea-1") == true)
    }

    @Test("an execution refresh that started before a stop can't put back the running state")
    func executionRefreshDuringStopIsDropped() async throws {
        let gate = LoadGate()
        let stopped = LockedFlag()
        let reads = LockedCounter()
        let client = Self.asyncRouted { method, path in
            if method == .post { stopped.value = true; return (204, "") }
            if Self.plainPath(path) == "/sandboxes/sbx-1/execs/exe-1" {
                // The first read is the refresh, held until the stop is done, and answers running.
                if reads.next() == 0 { await gate.hold(); return (200, Self.executionObject(id: "exe-1")) }
                return (200, Self.executionObject(id: "exe-1", stoppedAt: stopped.value ? "2026-11-21T10:01:00Z" : nil))
            }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, Self.list([Self.execution(id: "exe-1")])) }
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()
        let execution = try #require(store.executions.first)

        let refresh = Task { await store.loadExecution("exe-1") }
        await gate.waitUntilEntered(count: 1)
        await store.stop(execution)
        #expect(store.execution("exe-1")?.isRunning == false)
        await gate.open()
        await refresh.value

        #expect(store.execution("exe-1")?.isRunning == false)
    }

    @Test("a list reload that shows an opened execution stopped wins over the earlier running read")
    func listShowsStopAfterOpenedRead() async throws {
        let stopped = LockedFlag()
        let (client, _) = methodRouted { _, path in
            if Self.plainPath(path) == "/sandboxes/sbx-1/execs/exe-1" { return (200, Self.executionObject(id: "exe-1")) }
            if path.hasPrefix("/sandboxes/sbx-1/execs") {
                return (200, Self.list([stopped.value ? Self.execution(id: "exe-1", stoppedAt: "2026-11-21T10:01:00Z", exitCode: 0)
                                                      : Self.execution(id: "exe-1")]))
            }
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()
        await store.loadExecution("exe-1")
        #expect(store.execution("exe-1")?.isRunning == true)

        stopped.value = true
        await store.load()

        let execution = try #require(store.execution("exe-1"))
        #expect(execution.isRunning == false)
        #expect(execution.exitCode == 0)
        #expect(execution.canStop == false)
    }

    @Test("polling gives up on a status that never settles")
    func pollingGivesUp() async throws {
        let detailGets = LockedCounter()
        let (client, _) = methodRouted { _, path in
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            _ = detailGets.next()
            return (200, Self.sandbox(status: "creating"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1", pollInterval: .milliseconds(5))

        await store.load()

        try await waitUntil(timeout: .seconds(5)) { detailGets.value == 1 + SandboxDetailStore.maxPolls }
        try await Task.sleep(for: .milliseconds(100))
        #expect(detailGets.value == 1 + SandboxDetailStore.maxPolls)
    }

    @Test("leaving the screen stops the checking")
    func stopPolling() async throws {
        let detailGets = LockedCounter()
        let (client, _) = methodRouted { _, path in
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            _ = detailGets.next()
            return (200, Self.sandbox(status: "resuming"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1", pollInterval: .milliseconds(20))
        await store.load()

        store.stopPolling()
        try await Task.sleep(for: .milliseconds(150))

        #expect(detailGets.value == 1)
    }

    @Test("a running file transfer can't be stopped, so nothing is sent")
    func fileTransferCantStop() async throws {
        let (client, transport) = methodRouted { _, path in
            if path.hasPrefix("/sandboxes/sbx-1/execs") {
                return (200, Self.list([Self.execution(id: "exe-1", type: "files", operation: "upload")]))
            }
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()
        let upload = try #require(store.executions.first)
        #expect(upload.isRunning)
        #expect(!upload.canStop)

        await store.stop(upload)

        #expect(!transport.requests.contains { $0.method == .post })
        #expect(store.actionResult == nil)
    }

    @Test("leaving the screen while a load is in flight doesn't start polling afterwards")
    func leavingDuringLoadDoesNotPoll() async throws {
        let gate = LoadGate()
        let detailGets = LockedCounter()
        let client = Self.asyncRouted { _, path in
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, "[]") }
            if detailGets.next() == 0 { await gate.hold() }
            return (200, Self.sandbox(status: "resuming"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1", pollInterval: .milliseconds(10))
        let load = Task { await store.load() }
        await gate.waitUntilEntered(count: 1)

        store.stopPolling()
        await gate.open()
        await load.value
        try await Task.sleep(for: .milliseconds(150))

        #expect(detailGets.value == 1)
    }

    @Test("an execution read by ID stays after newer ones push it out of the recent list")
    func executionByIDOutlivesList() async throws {
        let (client, transport) = methodRouted { _, path in
            if path.hasPrefix("/sandboxes/sbx-1/execs/exe-old") {
                return (200, #"{"id":"exe-old","sandboxId":"sbx-1","type":"runs","operation":"stream","command":"sleep 600","userId":"usr-1","startedAt":"2026-11-21T09:00:00Z"}"#)
            }
            if path.hasPrefix("/sandboxes/sbx-1/execs") { return (200, Self.list([Self.execution(id: "exe-new")])) }
            return (200, Self.sandbox(status: "running"))
        }
        let store = SandboxDetailStore(client: client, ownerID: "tea-1", sandboxID: "sbx-1")
        await store.load()
        #expect(store.execution("exe-old") == nil)

        await store.loadExecution("exe-old")

        let old = try #require(store.execution("exe-old"))
        #expect(old.command == "sleep 600")
        #expect(old.canStop)
        #expect(transport.requests.contains { Self.plainPath($0.path ?? "") == "/sandboxes/sbx-1/execs/exe-old" })
    }

    // MARK: A group

    @Test("a group's details, snapshots and builds load together, newest first")
    func groupLoads() async throws {
        let snapshots = Self.list([Self.snapshot(id: "snp-old", requestedAt: "2026-11-20T10:00:00Z"),
                                   Self.snapshot(id: "snp-new", status: "archiving", requestedAt: "2026-11-21T10:00:00Z")])
        let builds = Self.list([Self.build(id: "bld-old", createdAt: "2026-11-20T10:00:00Z"),
                                Self.build(id: "bld-new", status: "failed", createdAt: "2026-11-21T10:00:00Z")])
        let (client, transport) = methodRouted { _, path in
            if path.hasPrefix("/sandbox-groups/sbg-1/snapshots") { return (200, snapshots) }
            if path.hasPrefix("/sandbox-groups/sbg-1/builds") { return (200, builds) }
            return (200, #"{"id":"sbg-1","ownerId":"tea-1","name":"default","region":"oregon","isDefault":true,"concurrencyLimit":10,"createdAt":"2026-11-13T10:00:00Z","updatedAt":"2026-11-13T10:00:00Z"}"#)
        }
        let store = SandboxGroupDetailStore(client: client, ownerID: "tea-1", groupID: "sbg-1")

        await store.load()

        #expect(store.group?.isDefault == true)
        #expect(store.snapshots.map(\.id) == ["snp-new", "snp-old"])
        #expect(store.snapshots.first?.status == "archiving")
        #expect(store.builds.map(\.id) == ["bld-new", "bld-old"])
        #expect(store.builds.last?.source == "docker.io/library/python:3.12")
        let snapshotPath = try #require(transport.requests.compactMap(\.path).first { $0.contains("/snapshots") })
        #expect(snapshotPath.contains("ownerId=tea-1"))
    }

    @Test("opening a snapshot or build reads it by ID, so a change after the group loaded shows")
    func artifactsReadByID() async throws {
        let (client, transport) = methodRouted { _, path in
            switch Self.plainPath(path) {
            case "/sandbox-groups/sbg-1/snapshots/snp-1":
                let entry = Self.snapshot(id: "snp-1", status: "available", requestedAt: "2026-11-21T10:00:00Z")
                return (200, String(entry.dropFirst(#"{"snapshot":"#.count).prefix { $0 != "}" }) + "}")
            case "/sandbox-groups/sbg-1/builds/bld-1":
                return (200, #"{"id":"bld-1","sandboxGroupId":"sbg-1","name":"img","source":{"repository":"docker.io/library","image":"python","reference":"3.12"},"sourceDigest":"sha256:abc","status":"failed","failureCode":"image_pull_failed","failureReason":"manifest unknown","createdAt":"2026-11-21T10:00:00Z","finishedAt":"2026-11-21T10:02:00Z"}"#)
            case "/sandbox-groups/sbg-1/snapshots":
                return (200, Self.list([Self.snapshot(id: "snp-1", status: "creating", requestedAt: "2026-11-21T10:00:00Z")]))
            case "/sandbox-groups/sbg-1/builds":
                return (200, Self.list([Self.build(id: "bld-1", status: "running", createdAt: "2026-11-21T10:00:00Z")]))
            default:
                return (500, #"{"message":"skip"}"#)
            }
        }
        let store = SandboxGroupDetailStore(client: client, ownerID: "tea-1", groupID: "sbg-1")
        await store.load()
        #expect(store.snapshot("snp-1")?.status == "creating")
        #expect(store.build("bld-1")?.status == "running")

        await store.loadSnapshot("snp-1")
        await store.loadBuild("bld-1")

        #expect(store.snapshot("snp-1")?.status == "available")
        let build = try #require(store.build("bld-1"))
        #expect(build.status == "failed")
        #expect(build.failureSummary == "Render couldn't pull the source image.")
        #expect(build.failureReason == "manifest unknown")
        #expect(build.finishedAt != nil)
        #expect(store.artifactErrorMessages.isEmpty)
        let snapshotRead = try #require(transport.requests.compactMap(\.path).first { $0.contains("/snapshots/snp-1") })
        #expect(snapshotRead.contains("ownerId=tea-1"))
    }

    @Test("deleting a snapshot removes it; a 404 counts as already gone")
    func deleteSnapshot() async throws {
        let alreadyGone = LockedFlag()
        let (client, transport) = methodRouted { method, path in
            if method == .delete { return alreadyGone.value ? (404, #"{"message":"not found"}"#) : (204, "") }
            if path.hasPrefix("/sandbox-groups/sbg-1/snapshots") {
                return (200, Self.list([Self.snapshot(id: "snp-1", requestedAt: "2026-11-21T10:00:00Z"),
                                        Self.snapshot(id: "snp-2", requestedAt: "2026-11-20T10:00:00Z")]))
            }
            if path.hasPrefix("/sandbox-groups/sbg-1/builds") { return (200, "[]") }
            return (500, #"{"message":"skip"}"#)
        }
        let store = SandboxGroupDetailStore(client: client, ownerID: "tea-1", groupID: "sbg-1")
        await store.load()

        #expect(await store.delete(store.snapshots[0]))
        #expect(store.snapshots.map(\.id) == ["snp-2"])
        let delete = try #require(transport.requests.first { $0.method == .delete })
        #expect(Self.plainPath(delete.path ?? "") == "/sandbox-groups/sbg-1/snapshots/snp-1")
        #expect(delete.path?.contains("ownerId=tea-1") == true)

        alreadyGone.value = true
        #expect(await store.delete(store.snapshots[0]))
        #expect(store.snapshots.isEmpty)
        #expect(store.actionResult?.isFailure == false)
    }

    @Test("a refused build delete keeps the build and reports Render's reason")
    func deleteBuildRefused() async throws {
        let (client, transport) = methodRouted { method, path in
            if method == .delete { return (409, #"{"message":"build is in use"}"#) }
            if path.hasPrefix("/sandbox-groups/sbg-1/builds") {
                return (200, Self.list([Self.build(id: "bld-1", createdAt: "2026-11-21T10:00:00Z")]))
            }
            if path.hasPrefix("/sandbox-groups/sbg-1/snapshots") { return (200, "[]") }
            return (500, #"{"message":"skip"}"#)
        }
        let store = SandboxGroupDetailStore(client: client, ownerID: "tea-1", groupID: "sbg-1")
        await store.load()

        #expect(await store.delete(store.builds[0]) == false)

        #expect(store.builds.map(\.id) == ["bld-1"])
        #expect(store.actionResult?.isFailure == true)
        #expect(store.actionResult?.message.contains("Build is in use") == true)
        #expect(store.deletingID == nil)
        let delete = try #require(transport.requests.first { $0.method == .delete })
        #expect(Self.plainPath(delete.path ?? "") == "/sandbox-groups/sbg-1/builds/bld-1")
    }

    // MARK: Display

    @Test("a digest source joins with @, a tag with :")
    func imageReferences() {
        #expect(SandboxBuild.imageReference(repository: "docker.io/library", image: "python", reference: "3.12")
            == "docker.io/library/python:3.12")
        #expect(SandboxBuild.imageReference(repository: "ghcr.io/me", image: "runner", reference: "sha256:abc")
            == "ghcr.io/me/runner@sha256:abc")
    }

    @Test("a failed build's code picks the main message, and an unknown code reads as an internal error")
    func buildFailureSummary() {
        func build(code: String?, reason: String?) -> SandboxBuild {
            SandboxBuild(id: "sbb-1", name: "img", source: "", sourceDigest: "", status: "failed",
                         failureCode: code, failureReason: reason, createdAt: .now, finishedAt: nil)
        }
        #expect(build(code: "image_pull_failed", reason: nil).failureSummary == "Render couldn't pull the source image.")
        #expect(build(code: "something_new", reason: nil).failureSummary
            == "The build failed because of an error on Render's side.")
        #expect(build(code: nil, reason: "registry said no").failureSummary == nil)
    }

    @Test("unknown values still get readable names")
    func display() {
        #expect(SandboxDisplay.statusName("some_new-state") == "Some new state")
        #expect(SandboxDisplay.networkPolicyName("deny-all") == "Deny All")
        #expect(SandboxDisplay.networkPolicyName("allow-some") == "Allow some")
        #expect(SandboxDisplay.duration(seconds: 0) == "Off")
    }
}
