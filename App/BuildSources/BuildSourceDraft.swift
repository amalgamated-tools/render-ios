import Foundation
import RenderAPI

/// The New Build Source sheet's draft, and the POST body it becomes.
///
/// What the live API showed (render-sdk-conformance, 2026-12-16):
/// - A git source needs only a repo and a runtime. Render fills in branch `main`, region `oregon`,
///   and for Docker `./Dockerfile` with context `.`, so blank fields are left out, not sent empty.
/// - Names are unique in a workspace: a taken one gets a 409.
/// - A repo Render can't see gets a 404 naming a GitHub API URL, explained in `BuildSourcesStore`.
/// Env vars and a project can be sent too. The app leaves them out: env vars are added on the new
/// source's Env Vars screen, and no other create screen in the app picks a project.
struct BuildSourceDraft: Equatable {
    typealias Runtime = Operations.CreateBuildSource.Input.Body.JsonPayload.GitPayload.RuntimePayload
    typealias Region = Operations.CreateBuildSource.Input.Body.JsonPayload.GitPayload.RegionPayload

    enum Kind: String, CaseIterable, Identifiable {
        case git, image
        var id: Self { self }
        var title: String { self == .git ? "Git Repository" : "Image" }
    }

    var name = ""
    var kind = Kind.git
    var repo = ""
    var branch = ""
    var rootDir = ""
    var runtime = Runtime.node
    var region = Region.oregon
    var buildCommand = ""
    var dockerfilePath = ""
    var dockerContext = ""
    /// One glob per line.
    var watchedPaths = ""
    /// One glob per line.
    var ignoredPaths = ""
    var imageURL = ""
    /// `nil` for a public image.
    var registryCredentialID: String?

    var isDocker: Bool { runtime == .docker }

    /// Why the draft can't be created yet, or `nil` when it can.
    /// - Parameter existingNames: The workspace's build source names. Render refuses a taken one.
    func problem(existingNames: [String]) -> String? {
        if Self.trimmed(name).isEmpty { return "A build source needs a name." }
        if let taken = nameProblem(existingNames: existingNames) { return taken }
        switch kind {
        case .git where Self.trimmed(repo).isEmpty: return "A build source needs a repository."
        case .image where Self.trimmed(imageURL).isEmpty: return "A build source needs an image URL."
        default: return nil
        }
    }

    /// Why the name can't be used, shown under the field. `nil` for a blank name: the disabled
    /// Create button says enough until something's typed.
    func nameProblem(existingNames: [String]) -> String? {
        let name = Self.trimmed(name)
        guard !name.isEmpty,
              existingNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        else { return nil }
        return "A build source named \(name) already exists."
    }

    func requestBody(ownerID: String) -> Operations.CreateBuildSource.Input.Body.JsonPayload {
        var body = Operations.CreateBuildSource.Input.Body.JsonPayload(ownerId: ownerID, name: Self.trimmed(name))
        switch kind {
        case .git:
            let watched = Self.globs(watchedPaths), ignored = Self.globs(ignoredPaths)
            body.git = .init(
                branch: Self.optional(branch),
                buildCommand: isDocker ? nil : Self.optional(buildCommand),
                buildFilter: watched.isEmpty && ignored.isEmpty ? nil : .init(paths: watched, ignoredPaths: ignored),
                dockerContext: isDocker ? Self.optional(dockerContext) : nil,
                dockerfilePath: isDocker ? Self.optional(dockerfilePath) : nil,
                runtime: runtime,
                region: region,
                repoUrl: Self.trimmed(repo),
                rootDir: Self.optional(rootDir)
            )
        case .image:
            body.image = .init(
                ownerId: ownerID,
                registryCredentialId: registryCredentialID,
                imageUrl: Self.trimmed(imageURL)
            )
        }
        return body
    }

    static func title(_ region: Region) -> String { region.rawValue.capitalized }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func optional(_ value: String) -> String? {
        let value = trimmed(value)
        return value.isEmpty ? nil : value
    }

    private static func globs(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { trimmed(String($0)) }.filter { !$0.isEmpty }
    }
}
