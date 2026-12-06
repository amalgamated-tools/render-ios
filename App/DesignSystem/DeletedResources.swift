import Observation

/// IDs of resources deleted from this device during this launch, so every list hides them at once.
///
/// A resource's screen can be opened from several lists (a workspace tab, a project, a blueprint, a
/// tapped notification), and each list owns its own store. Rather than threading a callback back to
/// whichever one opened it, a delete is recorded here and the lists filter by it. That also covers a
/// page that was already loading when the delete happened: it can still contain the resource, and
/// the filter hides it when it lands.
///
/// In memory only. Render's IDs are never reused, and a list loaded after relaunch no longer has
/// the resource.
@MainActor
@Observable
final class DeletedResources {
    static let shared = DeletedResources()

    private(set) var ids: Set<String> = []

    func insert(_ id: String) {
        ids.insert(id)
    }

    func contains(_ id: String) -> Bool {
        ids.contains(id)
    }
}
