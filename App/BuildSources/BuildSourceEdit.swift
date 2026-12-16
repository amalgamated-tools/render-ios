import Foundation
import RenderAPI

/// The Edit sheet's draft of a build source, and the PATCH body it becomes.
///
/// Runtime and region stay as they are: a runtime change rewrites how every linked service is built,
/// which belongs on the Dashboard, and Render doesn't move a build source between regions.
struct BuildSourceEdit: Equatable, Identifiable {
    struct Fields: Equatable {
        var name: String
        var repo = ""
        var branch = ""
        var rootDir = ""
        var buildCommand = ""
        var dockerfilePath = ""
        var dockerContext = ""
        /// One glob per line.
        var watchedPaths = ""
        /// One glob per line.
        var ignoredPaths = ""
        var imageURL = ""
    }

    enum Kind: Equatable {
        case git(isDocker: Bool)
        case image
    }

    let id: String
    let kind: Kind
    let original: Fields
    var fields: Fields

    /// `nil` for a build source Render didn't say the origin of: there's nothing to edit but the name,
    /// and a PATCH can't be checked against fields the app never saw.
    init?(_ source: BuildSource) {
        id = source.id
        var fields = Fields(name: source.name)
        switch source.origin {
        case .git(let git):
            kind = .git(isDocker: git.runtime == "docker")
            fields.repo = git.repo
            fields.branch = git.branch ?? ""
            fields.rootDir = git.rootDir ?? ""
            fields.buildCommand = git.buildCommand ?? ""
            fields.dockerfilePath = git.dockerfilePath ?? ""
            fields.dockerContext = git.dockerContext ?? ""
            fields.watchedPaths = git.watchedPaths.joined(separator: "\n")
            fields.ignoredPaths = git.ignoredPaths.joined(separator: "\n")
        case .image(let url):
            kind = .image
            fields.imageURL = url
        case .unknown:
            return nil
        }
        original = fields
        self.fields = fields
    }

    var hasChanges: Bool { fields != original }

    /// Why the draft can't be saved, or `nil` when it can.
    var problem: String? {
        if trimmed(fields.name).isEmpty { return "A build source needs a name." }
        switch kind {
        case .git:
            if trimmed(fields.repo).isEmpty { return "A build source needs a repository." }
        case .image:
            if trimmed(fields.imageURL).isEmpty { return "A build source needs an image." }
        }
        return nil
    }

    typealias Body = Operations.UpdateBuildSource.Input.Body.JsonPayload

    /// The fields that changed, or `nil` when none did. A cleared optional field is sent as `""`,
    /// which Render takes as "unset".
    var requestBody: Body? {
        guard hasChanges else { return nil }
        var body = Body()
        if let name = changed(\.name) { body.name = name }
        switch kind {
        case .git(let isDocker):
            var git = Body.GitPayload()
            var touched = false
            func set(_ key: KeyPath<Fields, String>, _ apply: (String) -> Void) {
                if let value = changed(key) { apply(value); touched = true }
            }
            set(\.repo) { git.repoUrl = $0 }
            set(\.branch) { git.branch = $0 }
            set(\.rootDir) { git.rootDir = $0 }
            if isDocker {
                set(\.dockerfilePath) { git.dockerfilePath = $0 }
                set(\.dockerContext) { git.dockerContext = $0 }
            } else {
                set(\.buildCommand) { git.buildCommand = $0 }
            }
            let watched = Self.globs(fields.watchedPaths)
            let ignored = Self.globs(fields.ignoredPaths)
            // Render takes both lists together, so a change to either sends both.
            if watched != Self.globs(original.watchedPaths) || ignored != Self.globs(original.ignoredPaths) {
                git.buildFilter = .init(paths: watched, ignoredPaths: ignored)
                touched = true
            }
            if touched { body.git = git }
        case .image:
            if let url = changed(\.imageURL) { body.image = .init(imageUrl: url) }
        }
        return body == Body() ? nil : body
    }

    private func changed(_ key: KeyPath<Fields, String>) -> String? {
        let value = trimmed(fields[keyPath: key])
        return value == trimmed(original[keyPath: key]) ? nil : value
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One glob per non-blank line.
    static func globs(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
