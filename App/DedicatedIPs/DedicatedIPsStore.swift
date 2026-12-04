import Foundation
import RenderAPI

/// A set of static outbound IPs the workspace's services in one region send traffic from.
struct DedicatedIPSet: Identifiable, Hashable, Sendable {
    enum Status: Hashable, Sendable {
        case creating, pending, running, failed, deleting, deleted
        /// `UNKNOWN`, or a status the app doesn't know yet; the raw value is shown as-is.
        case other(String)

        init(raw: String) {
            switch raw {
            case "CREATING": self = .creating
            case "PENDING": self = .pending
            case "RUNNING": self = .running
            case "FAILED": self = .failed
            case "DELETING": self = .deleting
            case "DELETED": self = .deleted
            default: self = .other(raw)
            }
        }

        var title: String {
            switch self {
            case .creating: "Creating"
            case .pending: "Pending"
            case .running: "Active"
            case .failed: "Failed"
            case .deleting: "Deleting"
            case .deleted: "Deleted"
            case .other(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    struct Environment: Identifiable, Hashable, Sendable {
        let id: String
        /// Nil when the environment couldn't be read; the ID is shown instead.
        var name: String?

        var displayName: String { name ?? id }
    }

    let id: String
    let name: String
    let description: String
    /// Render's region slug, such as `oregon`.
    let region: String
    let status: Status
    let addresses: [String]
    /// Empty means the set applies to every service in the workspace in its region.
    var environments: [Environment]
    let createdAt: Date

    var regionTitle: String { region.replacingOccurrences(of: "_", with: " ").capitalized }
}

/// The workspace's dedicated IP sets, read-only.
///
/// What the live API showed, which shaped this:
/// - `GET /dedicated-ips` takes no `limit` or `cursor` and returns a plain array, so one request
///   loads everything. The test workspace has none, so a populated response hasn't been seen live.
/// - The list items carry every field `GET /dedicated-ips/{id}` does, so there is no detail read.
/// - `status` and `region` are free text in responses (`Scripts/registry-ip-quirks.py`), so a value
///   Render adds later doesn't break the whole list.
/// - A set names its environments only by ID, so each is read for its name. A read that fails leaves
///   the ID on screen rather than failing the list.
@MainActor
@Observable
final class DedicatedIPsStore {
    /// By region, then name.
    private(set) var sets: [DedicatedIPSet] = []
    private(set) var hasLoaded = false
    private(set) var errorMessage: String?

    private let client: RenderClient
    let ownerID: String
    private var generation = 0

    init(client: RenderClient, ownerID: String) {
        self.client = client
        self.ownerID = ownerID
    }

    func set(id: String) -> DedicatedIPSet? { sets.first { $0.id == id } }

    func load() async {
        generation += 1
        let current = generation
        let client = client
        let ownerID = ownerID
        do {
            let listed = try await client.api
                .listDedicatedIps(query: .init(ownerId: ownerID))
                .ok.body.json
            let names = await Self.environmentNames(for: Set(listed.flatMap(\.environmentIds)), client: client)
            // A cancelled lookup returns nil like a missing environment, so a load cancelled here
            // would save IDs in place of names. Keep what's on screen instead.
            guard !Task.isCancelled, current == generation else { return }
            sets = listed
                .map { item in
                    DedicatedIPSet(
                        id: item.id,
                        name: item.name,
                        description: item.description,
                        region: item.region,
                        status: .init(raw: item.status),
                        addresses: item.ips,
                        environments: item.environmentIds.map { .init(id: $0, name: names[$0] ?? nil) },
                        createdAt: item.createdAt
                    )
                }
                .sorted {
                    ($0.region, $0.name.lowercased()) < ($1.region, $1.name.lowercased())
                }
            errorMessage = nil
        } catch {
            // A cancelled request isn't a failure: keep what's on screen and say nothing.
            guard !Task.isCancelled, current == generation else { return }
            errorMessage = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
        }
        hasLoaded = true
    }

    private static func environmentNames(for ids: Set<String>, client: RenderClient) async -> [String: String?] {
        await withTaskGroup(of: (String, String?).self) { group in
            for id in ids {
                group.addTask {
                    let name = try? await client.api
                        .retrieveEnvironment(path: .init(environmentId: id))
                        .ok.body.json.name
                    return (id, name)
                }
            }
            var names: [String: String?] = [:]
            for await (id, name) in group { names[id] = name }
            return names
        }
    }
}
