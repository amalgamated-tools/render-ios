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
}
