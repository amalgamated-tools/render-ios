import Foundation
import HTTPTypes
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

    @Test("lists hide a deleted service's ID")
    func deletedResourcesRecordsIDs() {
        let deleted = DeletedResources()
        #expect(!deleted.contains("srv-1"))
        deleted.insert("srv-1")
        #expect(deleted.contains("srv-1"))
        #expect(!deleted.contains("srv-2"))
    }
}
