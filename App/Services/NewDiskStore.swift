import Foundation
import Observation
import RenderAPI

/// The Add Disk form: what it checks before sending, and the one `POST /disks` call.
///
/// The checks mirror the rules Render enforces, so a mistake shows as the user types rather than
/// after a round trip. Render's own message is shown for anything else it refuses.
@MainActor
@Observable
final class NewDiskStore {
    static let defaultSizeText = "1"

    var name = ""
    var sizeText = NewDiskStore.defaultSizeText
    var mountPath = ""

    private(set) var isCreating = false
    /// Why Render refused the last attempt.
    private(set) var error: String?

    private let client: RenderClient
    let serviceID: String

    init(client: RenderClient, serviceID: String) {
        self.client = client
        self.serviceID = serviceID
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedMountPath: String { mountPath.trimmingCharacters(in: .whitespacesAndNewlines) }
    var sizeGB: Int? { Int(sizeText.trimmingCharacters(in: .whitespaces)) }

    /// Exact mount paths Render refuses (render.com/docs/disks#disallowed-mount-paths). A
    /// subdirectory of any of them is fine.
    static let disallowedMountPaths: Set<String> = [
        "/", "/opt", "/opt/render", "/opt/render/project", "/opt/render/project/src",
        "/home", "/home/render", "/etc", "/etc/secrets",
    ]

    /// Whether the path is one of ``disallowedMountPaths``, ignoring trailing slashes.
    static func isDisallowedMountPath(_ path: String) -> Bool {
        var normalized = Substring(path)
        while normalized.count > 1, normalized.hasSuffix("/") { normalized = normalized.dropLast() }
        return disallowedMountPaths.contains(String(normalized))
    }

    /// Why the form can't be sent yet, or nil if it can.
    var validationMessage: String? {
        if trimmedName.isEmpty { return "Enter a name." }
        guard let sizeGB else { return "Enter a size in GB." }
        if sizeGB < 1 { return "A disk must be at least 1 GB." }
        if trimmedMountPath.isEmpty { return "Enter a mount path." }
        if !trimmedMountPath.hasPrefix("/") { return "The mount path must start with /." }
        if Self.isDisallowedMountPath(trimmedMountPath) {
            return "Render doesn't allow a disk at \(trimmedMountPath). Use a folder inside it, e.g. \(trimmedMountPath == "/" ? "" : trimmedMountPath)/data."
        }
        return nil
    }

    /// The rule the form breaks, once the user has started filling it in. An untouched form says
    /// nothing, so the sheet doesn't open with a complaint.
    var formHint: String? {
        let untouched = name.isEmpty && mountPath.isEmpty && sizeText == Self.defaultSizeText
        return untouched ? nil : validationMessage
    }

    /// Adds the disk. Returns the new disk's name once Render has created it, or nil on failure, with
    /// the reason in ``error``.
    func create() async -> String? {
        guard !isCreating, validationMessage == nil, let sizeGB else { return nil }
        isCreating = true
        error = nil
        defer { isCreating = false }

        do {
            let disk = try await client.api.addDisk(
                body: .json(.init(
                    name: trimmedName,
                    sizeGB: sizeGB,
                    mountPath: trimmedMountPath,
                    serviceId: serviceID
                ))
            ).created.body.json
            return disk.name
        } catch {
            self.error = RenderError.wrapping(error).errorDescription ?? "Something went wrong."
            return nil
        }
    }
}
