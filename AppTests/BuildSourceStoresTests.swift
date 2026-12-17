import Foundation
import HTTPTypes
import OpenAPIRuntime
import RenderAPI
import RenderAPITestSupport
import Testing

@testable import RenderiOS

/// Build sources and their builds: decoding, unknown values, ordering, paging and failures.
@MainActor
@Suite("Build sources")
struct BuildSourceStoresTests {
    private nonisolated static func gitSourceJSON(
        id: String, name: String, runtime: String = "node", region: String = "oregon", services: String = "[]",
        filter: String = ""
    ) -> String {
        let buildFilter = filter.isEmpty ? "" : #","buildFilter":\#(filter)"#
        return #"{"buildSource":{"id":"\#(id)","name":"\#(name)","ownerId":"tea-1","git":{"repoUrl":"https://github.com/acme/app","branch":"main","runtime":"\#(runtime)","region":"\#(region)","buildCommand":"npm ci"\#(buildFilter)},"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-02T00:00:00Z","serviceLinks":\#(services)},"cursor":"c-\#(id)"}"#
    }

    private nonisolated static func imageSourceJSON(id: String, name: String) -> String {
        #"{"buildSource":{"id":"\#(id)","name":"\#(name)","ownerId":"tea-1","image":{"ownerId":"tea-1","imageUrl":"docker.io/library/nginx:1"},"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-02T00:00:00Z","serviceLinks":[]},"cursor":"c-\#(id)"}"#
    }

    private nonisolated static func buildJSON(id: String, status: String = "succeeded") -> String {
        #"{"build":{"id":"\#(id)","buildSourceId":"bs-1","buildRun":{"id":"br-\#(id)","status":"\#(status)","buildStartedAt":"2026-11-03T00:00:00Z","buildFinishedAt":"2026-11-03T00:01:30Z","runtime":"node","commitId":"0123456789abcdef","commitUrl":"https://github.com/acme/app/commit/0123456789abcdef"},"createdAt":"2026-11-03T00:00:00Z","updatedAt":"2026-11-03T00:01:30Z"},"cursor":"c-\#(id)"}"#
    }

    // MARK: - Build sources

    @Test("sources decode git and image origins, unknown runtimes and regions, and sort by name")
    func sourcesLoad() async {
        let (client, transport) = methodRouted { _, path in
            guard path.hasPrefix("/build-sources") else { return (404, #"{"message":"not found"}"#) }
            return (200, "[" + [
                Self.gitSourceJSON(
                    id: "bs-b", name: "web", runtime: "zig", region: "mars_1",
                    services: #"[{"id":"srv-2","name":"worker"},{"id":"srv-1","name":"api"}]"#,
                    filter: #"{"paths":["web/**"],"ignoredPaths":["docs/**"]}"#
                ),
                Self.imageSourceJSON(id: "bs-a", name: "Edge"),
            ].joined(separator: ",") + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")

        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.sources.map(\.id) == ["bs-a", "bs-b"])
        #expect(store.sources.first?.origin == .image(url: "docker.io/library/nginx:1"))
        let web = store.source(id: "bs-b")
        guard case .git(let git) = web?.origin else {
            Issue.record("expected a git origin")
            return
        }
        #expect(git.runtimeTitle == "Zig")
        #expect(git.regionTitle == "Mars 1")
        #expect(git.repoDisplay == "github.com/acme/app")
        #expect(git.watchedPaths == ["web/**"])
        #expect(git.ignoredPaths == ["docs/**"])
        #expect(web?.services.map(\.name) == ["api", "worker"])
        #expect(web?.originSummary == "github.com/acme/app · main")
        #expect(store.truncatedAt == nil)
        #expect(transport.requests.first?.path?.contains("ownerId=tea-1") == true)
    }

    @Test("sources read every page and say when they stop at the limit")
    func sourcesPaging() async {
        let (client, transport) = methodRouted { _, path in
            let page = path.contains("cursor=c-bs-2") ? [3, 4] : path.contains("cursor=") ? [] : [1, 2]
            return (200, "[" + page.map { Self.gitSourceJSON(id: "bs-\($0)", name: "s\($0)") }.joined(separator: ",") + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1", pageSize: 2, limit: 3)

        await store.load()

        #expect(store.sources.map(\.id) == ["bs-1", "bs-2", "bs-3"])
        #expect(store.truncatedAt == 3)
        #expect(transport.requests.count == 2)
    }

    @Test("a failed source load shows an error and keeps the last list")
    func sourcesFailure() async {
        let answers = FetchCounter()
        let (client, _) = methodRouted { _, _ in
            answers.next() == 0
                ? (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web") + "]")
                : (500, #"{"message":"boom"}"#)
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")

        await store.load()
        await store.load()

        #expect(store.hasLoaded)
        #expect(store.errorMessage != nil)
        #expect(store.sources.map(\.id) == ["bs-1"])
    }

    // MARK: - Builds

    @Test("builds decode commits, durations and unknown statuses, and page on request")
    func buildsPaging() async {
        let (client, transport) = methodRouted { _, path in
            guard path.hasPrefix("/build-sources/bs-1/builds") else { return (404, #"{"message":"not found"}"#) }
            if path.contains("cursor=c-b2") {
                return (200, "[" + Self.buildJSON(id: "b3", status: "queued_somewhere") + "]")
            }
            return (200, "[" + [Self.buildJSON(id: "b1"), Self.buildJSON(id: "b2", status: "inProgress")].joined(separator: ",") + "]")
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1", pageSize: 2)

        await store.load()

        #expect(store.builds.map(\.id) == ["b1", "b2"])
        #expect(store.hasMore)
        let first = store.builds.first
        #expect(first?.status == .succeeded)
        #expect(first?.title == "0123456")
        #expect(first?.duration == .seconds(90))
        #expect(first?.commitURL?.absoluteString == "https://github.com/acme/app/commit/0123456789abcdef")
        #expect(first?.runtime == "node")
        #expect(store.builds.last?.status?.title == "Building")

        await store.loadMore()

        #expect(store.builds.map(\.id) == ["b1", "b2", "b3"])
        #expect(store.builds.last?.status == .other("queued_somewhere"))
        #expect(store.builds.last?.status?.title == "Queued Somewhere")
        #expect(store.hasMore == false)
        #expect(transport.requests.count == 2)
    }

    @Test("an image build has no status and is titled by its reference")
    func imageBuild() async {
        let (client, _) = methodRouted { _, _ in
            (200, #"[{"build":{"id":"b1","buildSourceId":"bs-1","image":{"ref":"1.27","SHA":"sha256:abc","imageUrl":"docker.io/library/nginx"},"createdAt":"2026-11-03T00:00:00Z","updatedAt":"2026-11-03T00:00:00Z","assetsDeletedAt":"2026-11-04T00:00:00Z"},"cursor":"c-b1"}]"#)
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1")

        await store.load()

        #expect(store.builds.first?.status == nil)
        #expect(store.builds.first?.title == "1.27")
        #expect(store.builds.first?.imageDigest == "sha256:abc")
        #expect(store.builds.first?.imageURL == "docker.io/library/nginx")
        #expect(store.builds.first?.runtime == nil)
        #expect(store.builds.first?.assetsDeletedAt != nil)
        #expect(store.builds.first?.duration == nil)
    }

    @Test("a failed builds refresh shows an error and keeps the last list")
    func buildsFailure() async {
        let answers = FetchCounter()
        let (client, _) = methodRouted { _, _ in
            answers.next() == 0 ? (200, "[" + Self.buildJSON(id: "b1") + "]") : (503, #"{"message":"down"}"#)
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1")

        await store.load()
        await store.load()

        #expect(store.errorMessage != nil)
        #expect(store.builds.map(\.id) == ["b1"])
    }

    // MARK: - Triggering a build

    private nonisolated static func json(_ body: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    }

    /// The trigger's `201` body, as render-openapi's conformance run recorded it.
    private nonisolated static let triggeredJSON = #"{"buildRun":{"commitId":"039c347","id":"bld-1","runtime":"node","status":"created"},"buildSourceId":"bs-1","createdAt":"2026-12-13T19:11:34Z","deploys":[],"id":"bui-1","skippedServices":[],"updatedAt":"2026-12-13T19:11:34Z"}"#

    @Test("triggering a build sends the deploy scope and cache choice, reports it, and reloads builds")
    func triggerBuild() async throws {
        let (client, sent) = recordingClient { method, _ in
            method == .post ? (201, Self.triggeredJSON) : (200, "[" + Self.buildJSON(id: "bui-1", status: "created") + "]")
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1")

        await store.trigger(deploy: .none, clearCache: true)

        let post = try #require(sent.all.first { $0.method == .post })
        #expect(post.path == "/build-sources/bs-1/builds")
        let json = try Self.json(post.body)
        #expect((json["deploy"] as? [String: Any])?["serviceScope"] as? String == "none")
        #expect(json["clearCache"] as? String == "clear")
        #expect(store.actionResult?.isFailure == false)
        #expect(store.actionResult?.message.contains("won't deploy") == true)
        #expect(store.builds.map(\.id) == ["bui-1"])
        #expect(!store.isTriggering)
    }

    @Test("triggering with autodeploy asks for autodeploy_only and keeps the cache")
    func triggerBuildAutodeploy() async throws {
        let (client, sent) = recordingClient { method, _ in
            method == .post ? (201, Self.triggeredJSON) : (200, "[]")
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1")

        await store.trigger(deploy: .autodeployOnly, clearCache: false)

        let post = try #require(sent.all.first { $0.method == .post })
        let json = try Self.json(post.body)
        #expect((json["deploy"] as? [String: Any])?["serviceScope"] as? String == "autodeploy_only")
        #expect(json["clearCache"] as? String == "do_not_clear")
        #expect(store.actionResult?.isFailure == false)
    }

    @Test("a refused trigger shows Render's message and starts nothing")
    func triggerBuildFailure() async {
        let (client, sent) = recordingClient { _, _ in
            (403, #"{"message":"insufficient scope"}"#)
        }
        let store = BuildsStore(client: client, buildSourceID: "bs-1")

        await store.trigger(deploy: .autodeployOnly, clearCache: false)

        #expect(store.actionResult?.isFailure == true)
        #expect(sent.all.filter { $0.method == .get }.isEmpty)
    }

    // MARK: - Build-time configuration

    @Test("build source env vars load by page and write one key at a time")
    func envVars() async throws {
        let (client, sent) = recordingClient { method, path in
            switch method {
            case .get: (200, #"[{"envVar":{"key":"A","value":"1"},"cursor":"c1"}]"#)
            case .put: (200, #"{"key":"B","value":"2"}"#)
            case .delete: (204, "")
            default: (500, "")
            }
        }
        let backend = EnvVarBackend.buildSource(client: client, buildSourceID: "bs-1")

        #expect(backend.scope == .buildSource)
        let loaded = try await backend.load()
        #expect(loaded.elements.map(\.key) == ["A"])
        guard case .entry(let saved) = try await backend.save("B", "2") else {
            Issue.record("expected one entry back")
            return
        }
        #expect(saved == EnvVarEntry(key: "B", value: "2"))
        try await backend.delete("B")

        #expect(sent.all.map(\.path).contains("/build-sources/bs-1/env-vars/B"))
        let put = try #require(sent.all.first { $0.method == .put })
        #expect(try Self.json(put.body)["value"] as? String == "2")
    }

    @Test("build source secret files accept any 2xx on write and delete, and fail on a 4xx")
    func secretFiles() async throws {
        let answers = FetchCounter()
        let (client, sent) = recordingClient { method, _ in
            switch method {
            case .get: return (200, #"[{"secretFile":{"name":"a.txt","content":"x"},"cursor":"c1"}]"#)
            // The live write answered 200 with the file; an undocumented 201 must count too.
            case .put: return answers.next() == 0 ? (200, #"{"name":"b.txt","content":"y"}"#) : (201, "")
            case .delete: return (200, "")
            default: return (500, "")
            }
        }
        let backend = SecretFileBackend.buildSource(client: client, buildSourceID: "bs-1")

        let loaded = try await backend.load()
        #expect(loaded.elements.map(\.name) == ["a.txt"])
        for _ in 0..<2 {
            guard case .entry(let saved) = try await backend.save("b.txt", "y") else {
                Issue.record("expected one entry back")
                return
            }
            #expect(saved == SecretFileEntry(name: "b.txt", content: "y"))
        }
        try await backend.delete("b.txt")
        #expect(sent.all.contains { $0.method == .delete && $0.path == "/build-sources/bs-1/secret-files/b.txt" })

        let (refusing, _) = recordingClient { _, _ in (404, #"{"message":"not found"}"#) }
        await #expect(throws: (any Error).self) {
            try await SecretFileBackend.buildSource(client: refusing, buildSourceID: "bs-1").delete("b.txt")
        }
    }

    // MARK: - Editing

    /// A build source as the list decodes it.
    private func gitSource(runtime: String = "node", filter: String = "") async throws -> BuildSource {
        let page = "[" + Self.gitSourceJSON(id: "bs-1", name: "web", runtime: runtime, filter: filter) + "]"
        let (client, _) = methodRouted { _, _ in (200, page) }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()
        return try #require(store.source(id: "bs-1"))
    }

    @Test("an unchanged edit sends nothing, and a blank name or repo can't be saved")
    func editValidation() async throws {
        var edit = try #require(BuildSourceEdit(try await gitSource()))
        #expect(edit.requestBody == nil)
        #expect(edit.problem == nil)
        edit.fields.name = "  "
        #expect(edit.problem == "A build source needs a name.")
        edit.fields.name = "web"
        edit.fields.repo = ""
        #expect(edit.problem == "A build source needs a repository.")
    }

    @Test("an edit sends only the changed fields, trimmed, with a cleared field as empty")
    func editSendsChangedFields() async throws {
        var edit = try #require(BuildSourceEdit(try await gitSource()))
        edit.fields.branch = " release "
        edit.fields.buildCommand = ""
        let body = try #require(edit.requestBody)
        #expect(body.name == nil)
        #expect(body.git?.branch == "release")
        #expect(body.git?.buildCommand == "")
        #expect(body.git?.repoUrl == nil)
        #expect(body.git?.buildFilter == nil)
        #expect(body.image == nil)
    }

    @Test("a build filter change sends both lists, one glob per non-blank line")
    func editSendsBothFilterLists() async throws {
        var edit = try #require(BuildSourceEdit(try await gitSource(filter: #"{"paths":["web/**"],"ignoredPaths":["docs/**"]}"#)))
        #expect(edit.fields.watchedPaths == "web/**")
        edit.fields.watchedPaths = "web/**\n\n  api/** \n"
        let filter = try #require(edit.requestBody?.git?.buildFilter)
        #expect(filter.paths == ["web/**", "api/**"])
        #expect(filter.ignoredPaths == ["docs/**"])
    }

    @Test("a Docker build source edits its Dockerfile and context, never a build command")
    func editDocker() async throws {
        var edit = try #require(BuildSourceEdit(try await gitSource(runtime: "docker")))
        #expect(edit.kind == .git(isDocker: true))
        edit.fields.dockerfilePath = "./Dockerfile.prod"
        edit.fields.buildCommand = "ignored"
        let git = try #require(edit.requestBody?.git)
        #expect(git.dockerfilePath == "./Dockerfile.prod")
        #expect(git.buildCommand == nil)
    }

    @Test("saving PATCHes the build source, reports it, and reloads the list")
    func saveEdit() async throws {
        let (client, sent) = recordingClient { method, _ in
            switch method {
            case .patch:
                (200, #"{"id":"bs-1","name":"web-2","ownerId":"tea-1","git":{"repoUrl":"https://github.com/acme/app","branch":"main","runtime":"node"},"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-02T00:00:00Z","serviceLinks":[]}"#)
            default:
                (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web-2") + "]")
            }
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        var edit = try #require(BuildSourceEdit(try await gitSource()))
        edit.fields.name = "web-2"

        let failure = await store.save(edit)

        #expect(failure == nil)
        let patch = try #require(sent.all.first { $0.method == .patch })
        #expect(patch.path == "/build-sources/bs-1")
        #expect(try Self.json(patch.body)["name"] as? String == "web-2")
        #expect(store.source(id: "bs-1")?.name == "web-2")
        #expect(store.actionResult(for: "bs-1")?.isFailure == false)
        #expect(!store.isWriting)
    }

    @Test("a refused save returns Render's message for the sheet")
    func saveEditFailure() async throws {
        let (client, _) = recordingClient { method, _ in
            method == .patch ? (400, #"{"message":"invalid repo"}"#) : (200, "[]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        var edit = try #require(BuildSourceEdit(try await gitSource()))
        edit.fields.repo = "nope"

        let failure = await store.save(edit)

        #expect(failure?.contains("Invalid repo") == true)
        #expect(store.actionResult(for: "bs-1") == nil)
    }

    @Test("a saved edit shows Render's reply even when the reload after it fails")
    func saveEditReloadFails() async throws {
        let reloadFails = LockedFlag()
        let (client, _) = recordingClient { method, _ in
            if method == .patch {
                return (200, #"{"id":"bs-1","name":"web-2","ownerId":"tea-1","git":{"repoUrl":"https://github.com/acme/app","branch":"release","runtime":"node"},"createdAt":"2026-11-01T00:00:00Z","updatedAt":"2026-11-02T00:00:00Z","serviceLinks":[]}"#)
            }
            return reloadFails.value ? (500, #"{"message":"boom"}"#) : (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web") + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()
        let loaded = try #require(store.source(id: "bs-1"))
        var edit = try #require(BuildSourceEdit(loaded))
        edit.fields.name = "web-2"
        edit.fields.branch = "release"
        reloadFails.value = true

        #expect(await store.save(edit) == nil)

        let saved = try #require(store.source(id: "bs-1"))
        #expect(saved.name == "web-2")
        guard case .git(let git) = saved.origin else { Issue.record("expected a git source"); return }
        #expect(git.branch == "release")
    }

    // MARK: - Creating

    /// A create's `201` body, as the live API answered on 2026-12-16 (IDs changed).
    private nonisolated static let createdJSON = #"{"id":"bs-new","name":"api","ownerId":"tea-1","git":{"repoUrl":"https://github.com/acme/app","branch":"main","runtime":"node","region":"oregon"},"createdAt":"2026-12-16T00:00:00Z","updatedAt":"2026-12-16T00:00:00Z","serviceLinks":[]}"#

    @Test("a draft needs a unique name and a repo or image")
    func draftProblems() {
        var draft = BuildSourceDraft()
        #expect(draft.problem(existingNames: []) != nil)
        draft.name = " Web "
        #expect(draft.problem(existingNames: []) == "A build source needs a repository.")
        draft.repo = "https://github.com/acme/app"
        #expect(draft.problem(existingNames: ["web"])?.contains("already exists") == true)
        #expect(draft.problem(existingNames: ["api"]) == nil)
        draft.kind = .image
        #expect(draft.problem(existingNames: []) == "A build source needs an image URL.")
        draft.imageURL = "docker.io/library/nginx:1"
        #expect(draft.problem(existingNames: []) == nil)
    }

    @Test("a git draft sends trimmed fields, leaves blanks out, and sends Docker fields only for Docker")
    func draftGitBody() throws {
        var draft = BuildSourceDraft()
        draft.name = " api "
        draft.repo = " https://github.com/acme/app "
        draft.branch = "  "
        draft.rootDir = "services/api"
        draft.buildCommand = "npm ci"
        draft.dockerfilePath = "./Dockerfile.api"
        draft.watchedPaths = "services/api/**\n\n"
        draft.region = .frankfurt

        let git = try #require(draft.requestBody(ownerID: "tea-1").git)
        #expect(draft.requestBody(ownerID: "tea-1").name == "api")
        #expect(draft.requestBody(ownerID: "tea-1").image == nil)
        #expect(git.repoUrl == "https://github.com/acme/app")
        #expect(git.branch == nil)
        #expect(git.rootDir == "services/api")
        #expect(git.buildCommand == "npm ci")
        #expect(git.dockerfilePath == nil)
        #expect(git.region == .frankfurt)
        #expect(git.buildFilter?.paths == ["services/api/**"])
        #expect(git.buildFilter?.ignoredPaths == [])

        draft.runtime = .docker
        let docker = try #require(draft.requestBody(ownerID: "tea-1").git)
        #expect(docker.buildCommand == nil)
        #expect(docker.dockerfilePath == "./Dockerfile.api")
        #expect(docker.dockerContext == nil)
    }

    @Test("an image draft sends the image and its credential, and no git")
    func draftImageBody() throws {
        var draft = BuildSourceDraft()
        draft.name = "edge"
        draft.repo = "https://github.com/acme/app"
        draft.kind = .image
        draft.imageURL = "ghcr.io/acme/edge:1"
        draft.registryCredentialID = "rgc-1"

        let body = draft.requestBody(ownerID: "tea-1")
        #expect(body.git == nil)
        let image = try #require(body.image)
        #expect(image.imageUrl == "ghcr.io/acme/edge:1")
        #expect(image.ownerId == "tea-1")
        #expect(image.registryCredentialId == "rgc-1")
    }

    @Test("creating POSTs the draft, shows the new source at once, and returns its ID")
    func create() async throws {
        let reloadFails = LockedFlag()
        let (client, sent) = recordingClient { method, _ in
            if method == .post { return (201, Self.createdJSON) }
            return reloadFails.value ? (500, #"{"message":"boom"}"#) : (200, "[]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()
        reloadFails.value = true
        var draft = BuildSourceDraft()
        draft.name = "api"
        draft.repo = "https://github.com/acme/app"

        let result = await store.create(draft)

        #expect(result == .success("bs-new"))
        let post = try #require(sent.all.first { $0.method == .post })
        #expect(post.path == "/build-sources")
        let json = try Self.json(post.body)
        #expect(json["ownerId"] as? String == "tea-1")
        #expect((json["git"] as? [String: Any])?["runtime"] as? String == "node")
        #expect(store.source(id: "bs-new")?.name == "api")
        #expect(!store.isWriting)
    }

    @Test("a reload that works but doesn't list the new source yet keeps Render's reply")
    func createReloadMissesSource() async {
        let (client, _) = recordingClient { method, _ in
            method == .post ? (201, Self.createdJSON) : (200, "[]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        var draft = BuildSourceDraft()
        draft.name = "api"
        draft.repo = "https://github.com/acme/app"

        #expect(await store.create(draft) == .success("bs-new"))
        #expect(store.source(id: "bs-new")?.name == "api")
        #expect(store.errorMessage == nil)
    }

    @Test("a 201 the app can't read still counts as created: found by name, or reported without a retry")
    func createUnreadableReply() async throws {
        let reloadFails = LockedFlag()
        let (client, _) = recordingClient { method, _ in
            if method == .post { return (201, #"{"id":42}"#) }
            return reloadFails.value ? (500, #"{"message":"boom"}"#) : (200, "[" + Self.gitSourceJSON(id: "bs-new", name: "api") + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        var draft = BuildSourceDraft()
        draft.name = "api"
        draft.repo = "https://github.com/acme/app"

        #expect(await store.create(draft) == .success("bs-new"))

        reloadFails.value = true
        draft.name = "api-2"
        guard case .failure(let unread) = await store.create(draft) else { Issue.record("expected a failure"); return }
        #expect(unread.isCreated)
        #expect(unread.message.contains("Created api-2"))
    }

    @Test("the name hint shows only for a typed name that's taken")
    func draftNameProblem() {
        var draft = BuildSourceDraft()
        #expect(draft.nameProblem(existingNames: ["web"]) == nil)
        draft.name = "WEB "
        #expect(draft.nameProblem(existingNames: ["web"]) == "A build source named WEB already exists.")
        #expect(draft.nameProblem(existingNames: ["api"]) == nil)
    }

    @Test("a refused create explains a taken name or an unreachable repo, and keeps the list")
    func createFailures() async {
        let notFound = LockedFlag()
        let (client, _) = recordingClient { method, _ in
            method == .post ? (notFound.value ? 404 : 409, #"{"message":"nope"}"#) : (200, "[]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        var draft = BuildSourceDraft()
        draft.name = "api"
        draft.repo = "https://github.com/acme/private"

        guard case .failure(let taken) = await store.create(draft) else { Issue.record("expected a failure"); return }
        #expect(taken.message.contains("already exists"))
        #expect(!taken.isCreated)

        notFound.value = true
        guard case .failure(let missing) = await store.create(draft) else { Issue.record("expected a failure"); return }
        #expect(missing.message.contains("can't reach that repository"))
        #expect(store.sources.isEmpty)
    }

    // MARK: - Deleting

    @Test("deleting removes the build source; one already gone counts as deleted")
    func delete() async {
        for status in [204, 404] {
            let (client, sent) = recordingClient { method, _ in
                method == .delete ? (status, status == 204 ? "" : #"{"message":"not found"}"#)
                    : (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web") + "]")
            }
            let store = BuildSourcesStore(client: client, ownerID: "tea-1")
            await store.load()

            #expect(await store.delete(id: "bs-1"))
            #expect(sent.all.last?.path == "/build-sources/bs-1")
            #expect(store.sources.isEmpty)
            #expect(store.actionResult(for: "bs-1") == nil)
        }
    }

    @Test("a 409 on delete explains that services still deploy from it, and keeps it")
    func deleteConflict() async {
        let (client, _) = recordingClient { method, _ in
            method == .delete ? (409, #"{"message":"build source has linked services"}"#)
                : (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web") + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()

        #expect(await store.delete(id: "bs-1") == false)
        #expect(store.actionResult(for: "bs-1")?.isFailure == true)
        #expect(store.actionResult(for: "bs-1")?.message.contains("Services still deploy") == true)
        #expect(store.source(id: "bs-1") != nil)
    }

    @Test("a refresh still in flight when a delete lands doesn't bring the source back")
    func deleteDuringRefresh() async {
        let gate = LoadGate(), holding = LockedFlag()
        let transport = StubTransport { request, _, _ in
            if request.method == .delete { return (HTTPResponse(status: .noContent), nil) }
            if holding.value { await gate.hold() }
            var response = HTTPResponse(status: .ok)
            response.headerFields = [.contentType: "application/json"]
            return (response, HTTPBody("[" + Self.gitSourceJSON(id: "bs-1", name: "web") + "]"))
        }
        let client = RenderClient(apiKeyProvider: StaticAPIKeyProvider("test-key"), retryPolicy: .none, transport: transport)
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()
        holding.value = true

        let reload = Task { await store.load() }
        await gate.waitUntilEntered(count: 1)
        #expect(await store.delete(id: "bs-1"))
        await gate.open()
        await reload.value

        #expect(store.source(id: "bs-1") == nil)
    }

    // MARK: - Linking

    @Test("linking a service PATCHes it with the build source and reloads the links")
    func linkService() async throws {
        let (client, sent) = recordingClient { method, path in
            if method == .patch {
                return (200, Fixtures.serviceJSON(id: "srv-9", type: "web_service", details: Fixtures.serviceDetailsJSON(for: "web_service")))
            }
            return (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web", services: #"[{"id":"srv-9","name":"api"}]"#) + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")

        #expect(await store.link(serviceID: "srv-9", serviceName: "api", to: "bs-1"))

        let patch = try #require(sent.all.first { $0.method == .patch })
        #expect(patch.path == "/services/srv-9")
        #expect(try Self.json(patch.body) as NSDictionary == ["buildSourceId": "bs-1"])
        #expect(store.source(id: "bs-1")?.services.map(\.id) == ["srv-9"])
        #expect(store.actionResult(for: "bs-1")?.message.contains("Linked api") == true)
    }

    @Test("a linked service shows at once and leaves its old source, even when the reload fails")
    func linkServiceReloadFails() async throws {
        let reloadFails = LockedFlag()
        let (client, _) = recordingClient { method, _ in
            if method == .patch {
                return (200, Fixtures.serviceJSON(id: "srv-9", type: "web_service", details: Fixtures.serviceDetailsJSON(for: "web_service")))
            }
            if reloadFails.value { return (500, #"{"message":"boom"}"#) }
            return (200, "[" + Self.gitSourceJSON(id: "bs-1", name: "web") + ","
                + Self.gitSourceJSON(id: "bs-2", name: "worker", services: #"[{"id":"srv-9","name":"api"}]"#) + "]")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")
        await store.load()
        reloadFails.value = true

        #expect(await store.link(serviceID: "srv-9", serviceName: "api", to: "bs-1"))

        #expect(store.source(id: "bs-1")?.services.map(\.id) == ["srv-9"])
        #expect(store.source(id: "bs-2")?.services.isEmpty == true)
    }

    @Test("a write's result shows only on its own build source")
    func resultsStayWithTheirSource() async {
        let (client, _) = recordingClient { _, _ in (200, Fixtures.envGroup()) }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")

        #expect(await store.linkEnvGroup(id: "evg-1", name: "shared", to: "bs-1"))

        #expect(store.actionResult(for: "bs-2") == nil)
        store.clearActionResult(for: "bs-2")
        #expect(store.actionResult(for: "bs-1")?.message.contains("Linked shared") == true)
        store.clearActionResult(for: "bs-1")
        #expect(store.actionResult(for: "bs-1") == nil)
    }

    @Test("env groups link and unlink by path, and a missing group shows as a failure")
    func envGroupLinks() async throws {
        let (client, sent) = recordingClient { method, path in
            if path.hasSuffix("evg-bad") { return (404, #"{"message":"env group not found"}"#) }
            return method == .post ? (200, Fixtures.envGroup()) : (204, "")
        }
        let store = BuildSourcesStore(client: client, ownerID: "tea-1")

        #expect(await store.linkEnvGroup(id: "evg-1", name: "shared", to: "bs-1"))
        #expect(sent.all.last?.method == .post)
        #expect(sent.all.last?.path == "/build-sources/bs-1/env-groups/evg-1")
        #expect(store.actionResult(for: "bs-1")?.message.contains("Linked shared") == true)

        #expect(await store.unlinkEnvGroup(id: "evg-1", name: "shared", from: "bs-1"))
        #expect(sent.all.last?.method == .delete)
        #expect(store.actionResult(for: "bs-1")?.message.contains("Unlinked shared") == true)

        #expect(await store.unlinkEnvGroup(id: "evg-bad", name: "gone", from: "bs-1") == false)
        #expect(store.actionResult(for: "bs-1")?.isFailure == true)
        #expect(store.actionResult(for: "bs-1")?.message == "Not found.")
    }
}
