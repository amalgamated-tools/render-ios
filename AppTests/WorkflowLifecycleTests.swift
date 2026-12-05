import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Renaming and deleting a workflow, and how the list behind the workflow's screen takes the change.
@MainActor
@Suite("Workflow rename and delete")
struct WorkflowLifecycleTests {
    /// A workflow as Render answers it, from a list or from a rename. The slug is fixed, as Render
    /// keeps it through a rename.
    nonisolated private static func workflowJSON(id: String = "wfl-1", name: String) -> String {
        """
        {"autoDeployTrigger":"commit","buildConfig":{"branch":"main","buildCommand":"pip install -r requirements.txt",\
        "repo":"https://github.com/example/sample","rootDir":"","runtime":"python"},\
        "createdAt":"2026-11-21T17:51:02Z","defaultVersionId":"wfv-1","id":"\(id)","name":"\(name)",\
        "ownerId":"tea-1","region":"oregon","runCommand":"python main.py","slug":"sample",\
        "updatedAt":"2026-11-21T17:51:44Z"}
        """
    }

    nonisolated private static func page(_ workflows: [String]) -> String {
        "[" + workflows.enumerated().map { #"{"cursor":"c\#($0.offset)","workflow":\#($0.element)}"# }
            .joined(separator: ",") + "]"
    }

    /// Answers a detail load: the workflow, one ready version, and no tasks or flows.
    nonisolated private static func detailRoute(_ path: String, name: String = "sample") -> (status: Int, body: String) {
        if path.contains("/workflowversions") {
            return (200, #"[{"cursor":"c","workflowVersion":{"createdAt":"2026-11-21T10:00:00Z","id":"wfv-1","name":"aaa111","status":"ready","workflowId":"wfl-1"}}]"#)
        }
        if path.hasPrefix("/workflows?") { return (200, page([workflowJSON(name: name)])) }
        return (200, "[]")
    }

    private static func summary(name: String = "sample") async throws -> WorkflowSummary {
        let (client, _) = RenderClient.routed { _ in (200, page([workflowJSON(name: name)])) }
        let list = WorkflowsStore(client: client, ownerID: Fixtures.ownerID)
        await list.load()
        return try #require(list.workflows.first)
    }

    nonisolated private static func client(
        _ route: @escaping @Sendable (HTTPRequest.Method, String) async -> (status: Int, body: String)
    ) -> (RenderClient, StubTransport) {
        let transport = StubTransport { request, _, _ in
            let answer = await route(request.method, request.path ?? "")
            var response = HTTPResponse(status: .init(code: answer.status))
            response.headerFields = [.contentType: "application/json"]
            return (response, answer.body.isEmpty ? nil : HTTPBody(answer.body))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        return (client, transport)
    }

    // MARK: - Rename

    @Test("a rename sends the trimmed name, keeps the slug, and tells the list")
    func rename() async throws {
        let (client, sent) = recordingClient { method, path in
            method == .patch ? (200, Self.workflowJSON(name: "renamed")) : Self.detailRoute(path)
        }
        var changed: [WorkflowSummary] = []
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary(), onChange: { changed.append($0) })

        await store.rename(to: "  renamed \n")

        let request = try #require(sent.all.last)
        #expect(request.method == .patch)
        #expect(request.path == "/workflows/wfl-1")
        let body = try #require(JSONSerialization.jsonObject(with: Data(request.body.utf8)) as? [String: Any])
        #expect(body.keys.sorted() == ["name"])
        #expect(body["name"] as? String == "renamed")
        #expect(store.workflow.name == "renamed")
        #expect(store.workflow.slug == "sample")
        #expect(changed.map(\.name) == ["renamed"])
        #expect(store.actionResult?.isFailure == false)
    }

    @Test("a blank or unchanged name sends nothing, since Render would accept a blank one")
    func blankName() async throws {
        let (client, transport) = Self.client { _, path in Self.detailRoute(path) }
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary())

        await store.rename(to: "   ")
        await store.rename(to: "sample")

        #expect(transport.requests.isEmpty)
        #expect(store.workflow.name == "sample")
    }

    @Test("a refused rename keeps the old name and says why")
    func renameFails() async throws {
        let (client, _) = Self.client { method, path in
            method == .patch ? (403, #"{"message":"forbidden"}"#) : Self.detailRoute(path)
        }
        var changed: [WorkflowSummary] = []
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary(), onChange: { changed.append($0) })

        await store.rename(to: "renamed")

        #expect(store.workflow.name == "sample")
        #expect(changed.isEmpty)
        #expect(store.actionResult?.isFailure == true)
    }

    @Test("a load in flight during a rename doesn't put the old name back")
    func renameDuringLoad() async throws {
        let gate = LoadGate()
        let (client, _) = Self.client { method, path in
            if method == .patch { return (200, Self.workflowJSON(name: "renamed")) }
            // Fetched before the rename, so it still has the old name.
            if path.hasPrefix("/workflows?") { await gate.hold() }
            return Self.detailRoute(path, name: "sample")
        }
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary())

        let load = Task { await store.load() }
        await gate.waitUntilEntered(count: 1)
        await store.rename(to: "renamed")
        await gate.open()
        await load.value

        #expect(store.hasLoaded)
        #expect(store.workflow.name == "renamed")
    }

    @Test("a rename whose response has no slug keeps the old one, not the new name")
    func renameWithoutSlug() async throws {
        let (client, _) = Self.client { method, path in
            guard method == .patch else { return Self.detailRoute(path) }
            return (200, Self.workflowJSON(name: "renamed").replacingOccurrences(of: #""slug":"sample","#, with: ""))
        }
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary())

        await store.rename(to: "renamed")

        #expect(store.workflow.name == "renamed")
        #expect(store.workflow.slug == "sample")
    }

    // MARK: - Delete

    @Test("a delete closes the screen, tells the list, and stops further loads")
    func delete() async throws {
        let (client, transport) = Self.client { method, path in
            method == .delete ? (204, "") : Self.detailRoute(path)
        }
        var deleted: [WorkflowSummary] = []
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary(), onDelete: { deleted.append($0) })

        #expect(await store.delete())

        let request = try #require(transport.requests.last)
        #expect(request.method == .delete)
        #expect(request.path == "/workflows/wfl-1")
        #expect(store.isDeleted)
        #expect(deleted.map(\.id) == ["wfl-1"])

        await store.load()
        #expect(transport.requests.count == 1)
    }

    @Test("a load in flight during a delete doesn't fill the closing screen", arguments: [200, 404])
    func deleteDuringLoad(heldStatus: Int) async throws {
        let gate = LoadGate()
        let (client, _) = Self.client { method, path in
            if method == .delete { return (204, "") }
            if path.hasPrefix("/workflows?") {
                await gate.hold()
                // Either the load's answer from before the delete, or the failure after it.
                if heldStatus != 200 { return (heldStatus, #"{"message":"not found"}"#) }
            }
            return Self.detailRoute(path)
        }
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary())

        let load = Task { await store.load() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete())
        await gate.open()
        await load.value

        #expect(store.isDeleted)
        #expect(!store.hasLoaded)
        #expect(store.errorMessage == nil)
        #expect(store.versions.isEmpty)
        #expect(store.workflow.name == "sample")
    }

    @Test("a workflow that's already gone counts as deleted")
    func deleteAlreadyGone() async throws {
        let (client, _) = Self.client { method, path in
            method == .delete ? (404, #"{"message":"not found"}"#) : Self.detailRoute(path)
        }
        var deleted = 0
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary(), onDelete: { _ in deleted += 1 })

        #expect(await store.delete())
        #expect(store.isDeleted && deleted == 1)
        #expect(store.actionResult == nil)
    }

    @Test("a refused delete keeps the screen open and says why")
    func deleteFails() async throws {
        let (client, _) = Self.client { method, path in
            method == .delete ? (500, #"{"message":"boom"}"#) : Self.detailRoute(path)
        }
        var deleted = 0
        let store = WorkflowDetailStore(client: client, workflow: try await Self.summary(), onDelete: { _ in deleted += 1 })

        #expect(await store.delete() == false)
        #expect(!store.isDeleted && deleted == 0)
        #expect(store.actionResult?.isFailure == true)
    }

    // MARK: - The list

    @Test("a list load in flight keeps a rename and a delete made meanwhile")
    func listKeepsChanges() async throws {
        let gate = LoadGate()
        let holding = LockedFlag()
        let (client, _) = Self.client { _, _ in
            if holding.value { await gate.hold() }
            // Fetched before either change.
            return (200, Self.page([Self.workflowJSON(id: "wfl-1", name: "alpha"), Self.workflowJSON(id: "wfl-2", name: "beta")]))
        }
        let list = WorkflowsStore(client: client, ownerID: Fixtures.ownerID)
        await list.load()
        let (alpha, beta) = (list.sortedWorkflows[0], list.sortedWorkflows[1])
        holding.value = true

        let load = Task { await list.load() }
        await gate.waitUntilEntered(count: 1)
        let (renameClient, _) = Self.client { _, _ in (200, Self.workflowJSON(id: "wfl-1", name: "zeta")) }
        let detail = WorkflowDetailStore(client: renameClient, workflow: alpha, onChange: { list.replace($0) })
        await detail.rename(to: "zeta")
        list.remove(beta)
        await gate.open()
        await load.value

        #expect(list.sortedWorkflows.map(\.name) == ["zeta"])
        #expect(list.actionResult?.message == "Deleted beta.")
    }
}
