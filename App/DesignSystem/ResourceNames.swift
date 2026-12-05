import RenderAPI

/// Looks up resource names for screens whose API answers carry only resource IDs.
enum ResourceNames {
    /// Looks up each resource's name by its ID prefix. A name that can't be found is nil and the ID is
    /// shown instead; a failed lookup never fails the list.
    ///
    /// A cancelled lookup also comes back nil, so a caller must check `Task.isCancelled` before saving
    /// names, or it would save IDs where the names belong.
    static func lookUp(_ ids: Set<String>, client: RenderClient) async -> [String: String?] {
        await withTaskGroup(of: (String, String?).self) { group in
            for id in ids {
                group.addTask {
                    let name: String?
                    if id.hasPrefix("srv-") || id.hasPrefix("crn-") {
                        name = try? await client.api.retrieveService(path: .init(serviceId: id)).ok.body.json.name
                    } else if id.hasPrefix("dpg-") {
                        name = try? await client.api.retrievePostgres(path: .init(postgresId: id)).ok.body.json.name
                    } else if id.hasPrefix("red-") {
                        name = try? await client.api.retrieveKeyValue(path: .init(redisId: id)).ok.body.json.name
                    } else {
                        name = nil
                    }
                    return (id, name)
                }
            }
            var names: [String: String?] = [:]
            for await (id, name) in group { names[id] = name }
            return names
        }
    }
}
