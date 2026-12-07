import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Editing and deleting a service from its screen: which fields each type can edit, that only the
/// changed ones are sent, and that a deleted service stays deleted.
@MainActor
@Suite("Editing and deleting a service")
struct ServiceEditTests {
    /// A service as `GET /services/{id}` answers, optionally built from a repo on `main`.
    private static func serviceJSON(type: String, runtime: String = "node", repo: Bool = true) -> String {
        let json = Fixtures.serviceJSON(type: type, details: Fixtures.serviceDetailsJSON(for: type, runtime: runtime))
        guard repo else { return json }
        return json.replacingOccurrences(
            of: #""rootDir""#,
            with: #""repo":"https://github.com/acme/api","branch":"main","rootDir""#
        )
    }

    /// A loaded store whose service is `service`, answering PATCH with `patchStatus` and DELETE
    /// with `deleteStatus`.
    private func loaded(
        _ service: String,
        patchStatus: Int = 200,
        deleteStatus: Int = 204
    ) async -> (ServiceDetailStore, SentRequests) {
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .patch:
                patchStatus == 200 ? (200, service) : (patchStatus, #"{"message":"plan not allowed"}"#)
            case .delete:
                (deleteStatus, deleteStatus == 204 ? "" : #"{"message":"nope"}"#)
            default:
                if path.contains("/deploys") {
                    (200, Fixtures.deploysPage([(id: "dep-1", status: "live")]))
                } else if path.contains("/custom-domains") {
                    (200, Fixtures.customDomainsPage([]))
                } else {
                    (200, service)
                }
            }
        }
        let store = ServiceDetailStore(client: client, serviceID: "srv-1", pollInterval: .seconds(3600))
        await store.load()
        return (store, sent)
    }

    /// The one PATCH sent, as a dictionary.
    private func patchBody(_ sent: SentRequests) throws -> NSDictionary {
        let patches = sent.all.filter { $0.method == .patch }
        try #require(patches.count == 1)
        #expect(patches[0].path.hasSuffix("/services/srv-1"))
        let object = try JSONSerialization.jsonObject(with: Data(patches[0].body.utf8))
        return try #require(object as? NSDictionary)
    }

    @Test("an untouched draft has nothing to send")
    func untouchedDraftSendsNothing() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"))
        let edit = ServiceEdit(try #require(store.service))

        #expect(!edit.hasChanges)
        #expect(edit.requestBody == nil)
        #expect(await store.save(edit) == nil)
        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("padding Render sent on an untouched field isn't a change, and isn't sent")
    func paddedOriginalIsUnchanged() async throws {
        let json = Self.serviceJSON(type: "web_service")
            .replacingOccurrences(of: #""startCommand":"npm start""#, with: #""startCommand":"npm start\n""#)
            .replacingOccurrences(of: #""buildCommand":"npm ci""#, with: #""buildCommand":"  npm ci""#)
        let (store, sent) = await loaded(json)
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.fields.startCommand == "npm start\n")
        #expect(!edit.hasChanges)

        edit.fields.name = "api-2"
        #expect(await store.save(edit) == nil)
        #expect(try patchBody(sent) == ["name": "api-2"] as NSDictionary)
    }

    @Test("a rename sends only the name")
    func renameSendsOnlyName() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"))
        var edit = ServiceEdit(try #require(store.service))
        edit.fields.name = "  api-v2 "

        #expect(await store.save(edit) == nil)

        #expect(try patchBody(sent) == ["name": "api-v2"] as NSDictionary)
        #expect(store.actionResult?.isFailure == false)
    }

    @Test("branch and auto-deploy are sent at the top level")
    func branchAndAutoDeploy() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "background_worker"))
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.isRepoBacked)
        edit.fields.branch = "release"
        edit.fields.isAutoDeployEnabled = false

        #expect(await store.save(edit) == nil)

        #expect(try patchBody(sent) == ["branch": "release", "autoDeploy": "no"] as NSDictionary)
    }

    @Test("a service not built from a repo offers no branch or auto-deploy")
    func imageServiceHasNoSourceFields() async throws {
        let (store, _) = await loaded(Self.serviceJSON(type: "web_service", runtime: "image", repo: false))
        var edit = ServiceEdit(try #require(store.service))

        #expect(!edit.isRepoBacked)
        #expect(edit.commandStyle == .none)
        // Even if the fields change somehow, nothing about them is sent.
        edit.fields.branch = "main"
        edit.fields.startCommand = "./run"
        #expect(!edit.hasChanges)
    }

    @Test("a web service's plan and start command go in its service details, without the build command")
    func webPlanAndStartCommand() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"))
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.planChoices == ServiceEdit.paidPlans)
        #expect(!edit.isFreePlan)
        #expect(edit.fields.buildCommand == "npm ci")
        #expect(edit.fields.startCommand == "npm start")
        edit.fields.plan = .standard
        edit.fields.startCommand = "node server.js"

        #expect(edit.planChanged)
        #expect(await store.save(edit) == nil)

        let expected: NSDictionary = [
            "serviceDetails": ["plan": "standard", "envSpecificDetails": ["startCommand": "node server.js"]],
        ]
        #expect(try patchBody(sent) == expected)
        #expect(store.actionResult?.message.contains("next deploy") == true)
    }

    @Test("a free web service offers no plans, since Render won't move it between free and paid")
    func freeServiceHasNoPlans() async throws {
        let json = Self.serviceJSON(type: "web_service").replacingOccurrences(of: #""plan":"starter""#, with: #""plan":"free""#)
        let (store, _) = await loaded(json)
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.isFreePlan)
        #expect(edit.planChoices.isEmpty)
        // Even if the plan changes somehow, it isn't sent.
        edit.fields.plan = .starter
        #expect(!edit.planChanged)
        #expect(!edit.hasChanges)
    }

    @Test("a private service's plan is sent as a paid plan, and free isn't offered")
    func privateServicePlan() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "private_service"))
        var edit = ServiceEdit(try #require(store.service))
        #expect(!edit.planChoices.contains(.free))
        edit.fields.plan = .pro

        #expect(await store.save(edit) == nil)

        #expect(try patchBody(sent) == ["serviceDetails": ["plan": "pro"]] as NSDictionary)
    }

    @Test("a static site edits its build command, and has no plan or start command")
    func staticSiteBuildCommand() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "static_site"))
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.planChoices.isEmpty)
        #expect(edit.commandStyle == .buildOnly)
        edit.fields.buildCommand = "pnpm build"

        #expect(await store.save(edit) == nil)

        #expect(try patchBody(sent) == ["serviceDetails": ["buildCommand": "pnpm build"]] as NSDictionary)
    }

    @Test("a Docker service's start command is sent as its Docker command")
    func dockerCommand() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "cron_job", runtime: "docker"))
        var edit = ServiceEdit(try #require(store.service))
        #expect(edit.commandStyle == .dockerCommand)
        edit.fields.startCommand = "./job --once"

        #expect(await store.save(edit) == nil)

        let expected: NSDictionary = ["serviceDetails": ["envSpecificDetails": ["dockerCommand": "./job --once"]]]
        #expect(try patchBody(sent) == expected)
    }

    @Test("a blank name or start command is refused without a request")
    func blankFieldsAreRefused() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"))
        var edit = ServiceEdit(try #require(store.service))
        edit.fields.name = "   "
        #expect(edit.problem != nil)
        #expect(await store.save(edit) != nil)

        edit.fields.name = "api"
        edit.fields.startCommand = ""
        #expect(edit.problem != nil)
        #expect(await store.save(edit) != nil)

        #expect(!sent.all.contains { $0.method == .patch })
    }

    @Test("a failed save returns Render's message for the sheet, and changes nothing")
    func failedSave() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"), patchStatus: 400)
        var edit = ServiceEdit(try #require(store.service))
        edit.fields.plan = .pro

        let failure = await store.save(edit)

        #expect(failure?.localizedCaseInsensitiveContains("plan not allowed") == true)
        #expect(store.actionResult == nil)
        #expect(store.service?.details.plan == .starter)
        #expect(sent.all.filter { $0.method == .patch }.count == 1)
    }

    @Test("a failed save reloads, so a part Render applied anyway shows on the screen")
    func failedSaveReloads() async throws {
        // Render answers the PATCH with an error but has already applied the rename.
        let renamed = LockedFlag()
        let original = Self.serviceJSON(type: "web_service")
        let (client, _) = recordingClient { method, path in
            if method == .patch {
                renamed.value = true
                return (400, #"{"message":"plan not allowed"}"#)
            }
            if path.contains("/deploys") { return (200, Fixtures.deploysPage([(id: "dep-1", status: "live")])) }
            if path.contains("/custom-domains") { return (200, Fixtures.customDomainsPage([])) }
            return (200, renamed.value ? original.replacingOccurrences(of: #""name":"api""#, with: #""name":"renamed""#) : original)
        }
        let store = ServiceDetailStore(client: client, serviceID: "srv-1", pollInterval: .seconds(3600))
        await store.load()
        var edit = ServiceEdit(try #require(store.service))
        edit.fields.name = "renamed"
        edit.fields.plan = .pro

        #expect(await store.save(edit) != nil)
        #expect(store.service?.name == "renamed")

        // The sheet rebases its draft on what Render kept: the rename is no longer a change, the
        // plan still is, and changing the name back now sends it.
        var next = edit.rebased(onto: try #require(store.service))
        #expect(next.original.name == "renamed")
        #expect(next.planChanged)
        #expect(next.requestBody?.name == nil)
        next.fields.name = "api"
        #expect(next.requestBody?.name == "api")
    }

    @Test("delete sends DELETE, and the deleted screen never loads again")
    func deleteStopsReloading() async throws {
        let (store, sent) = await loaded(Self.serviceJSON(type: "web_service"))

        #expect(await store.delete())

        #expect(store.isDeleted)
        let deletes = sent.all.filter { $0.method == .delete }
        #expect(deletes.map(\.path) == ["/services/srv-1"])
        let before = sent.all.count
        await store.refresh()
        await store.load()
        await store.perform(.restart)
        #expect(sent.all.count == before)
    }

    @Test("a service that's already gone counts as deleted")
    func deleteNotFound() async throws {
        let (store, _) = await loaded(Self.serviceJSON(type: "web_service"), deleteStatus: 404)

        #expect(await store.delete())
        #expect(store.isDeleted)
    }

    @Test("a failed delete keeps the screen, and says why")
    func failedDelete() async throws {
        let (store, _) = await loaded(Self.serviceJSON(type: "web_service"), deleteStatus: 500)

        #expect(await store.delete() == false)
        #expect(!store.isDeleted)
        #expect(store.actionResult?.isFailure == true)
    }

    @Test("a reload already loading when the delete lands changes nothing")
    func reloadAfterDeleteIsDropped() async throws {
        let gate = LoadGate(), holding = LockedFlag()
        let service = Self.serviceJSON(type: "web_service")
        let transport = StubTransport { request, _, _ in
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            let path = request.path ?? ""
            if request.method == .delete { return (HTTPResponse(status: .noContent), nil) }
            if path.contains("/deploys") { return (response, HTTPBody(Fixtures.deploysPage([(id: "dep-1", status: "live")]))) }
            if path.contains("/custom-domains") { return (response, HTTPBody(Fixtures.customDomainsPage([]))) }
            if holding.value {
                // The held reload comes back as the service is by then: gone.
                await gate.hold()
                response.status = .notFound
                return (response, HTTPBody(#"{"message":"service not found"}"#))
            }
            return (response, HTTPBody(service))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = ServiceDetailStore(client: client, serviceID: "srv-1", pollInterval: .seconds(3600))
        await store.load()
        holding.value = true

        let reload = Task { await store.refresh() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete())
        await gate.open()
        await reload.value

        #expect(store.isDeleted)
        #expect(store.errorMessage == nil)
        #expect(store.service?.name == "api")
    }

    @Test("a deploy still loading when the delete lands is dropped, and nothing more is asked for")
    func deployAfterDeleteIsDropped() async throws {
        let gate = LoadGate(), holding = LockedFlag(), afterDelete = LockedFlag(), lateRequests = LockedFlag()
        let service = Self.serviceJSON(type: "web_service")
        let transport = StubTransport { request, _, _ in
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            let path = request.path ?? ""
            if request.method == .delete { return (HTTPResponse(status: .noContent), nil) }
            if path.contains("/deploys") {
                guard holding.value else { return (response, HTTPBody(Fixtures.deploysPage([(id: "dep-1", status: "live")]))) }
                await gate.hold()
                return (response, HTTPBody(Fixtures.deploysPage([(id: "dep-2", status: "live")])))
            }
            if path.contains("/custom-domains") {
                if afterDelete.value { lateRequests.value = true }
                return (response, HTTPBody(Fixtures.customDomainsPage([])))
            }
            return (response, HTTPBody(service))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = ServiceDetailStore(client: client, serviceID: "srv-1", pollInterval: .seconds(3600))
        await store.load()
        holding.value = true

        let reload = Task { await store.refresh() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete())
        afterDelete.value = true
        await gate.open()
        await reload.value

        #expect(store.latestDeploy?.id == "dep-1")
        #expect(!lateRequests.value)
    }

    @Test("lists hide a deleted service's ID")
    func deletedResourcesRecordsIDs() {
        let deleted = DeletedResources()
        #expect(!deleted.contains("srv-1"))
        deleted.insert("srv-1")
        #expect(deleted.contains("srv-1"))
        #expect(!deleted.contains("srv-2"))
    }
}
