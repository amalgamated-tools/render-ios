import Foundation
import RenderAPI

/// The Edit sheet's draft of a service's settings, and the `PATCH /services/{id}` body it becomes.
///
/// Only the fields that differ from the service as loaded are sent. A PATCH writes every field it
/// carries, so sending an unchanged copy of a field would overwrite a change someone made in the
/// dashboard after this screen loaded.
struct ServiceEdit: Equatable, Sendable {
    /// What the service's command fields mean, which depends on how it builds.
    enum CommandStyle: Equatable, Sendable {
        /// No commands to edit: an image-backed service, or one whose details can't be trusted.
        case none
        /// A static site: a build command and no start command.
        case buildOnly
        /// A native runtime: a build command and a start command.
        case buildAndStart
        /// Docker: the start command is the Docker command, and the Dockerfile does the build.
        case dockerCommand
    }

    struct Fields: Equatable, Sendable {
        var name: String
        var branch: String
        var isAutoDeployEnabled: Bool
        var plan: Components.Schemas.Plan?
        var buildCommand: String
        var startCommand: String
    }

    let type: Components.Schemas.ServiceType
    /// Branch and auto-deploy only mean something for a service built from a repo.
    let isRepoBacked: Bool
    let commandStyle: CommandStyle
    /// The plans the picker offers, the current one included. Empty when the plan can't be edited.
    let planChoices: [Components.Schemas.Plan]
    /// On the free plan, which Render's API won't change: it refuses moves between free and paid.
    let isFreePlan: Bool
    let original: Fields
    var fields: Fields

    init(_ service: ServiceDetailModel) {
        let details = service.details
        // Details that decoded as another type say nothing reliable about plans or commands, and
        // sending the wrong type's body would be worse than offering less.
        let trusted = details.matchesDeclaredType
        type = service.type
        isRepoBacked = service.repo != nil

        if !trusted {
            commandStyle = .none
        } else if service.type == .staticSite {
            commandStyle = .buildOnly
        } else if details.runtime == .image {
            commandStyle = .none
        } else if details.runtime == .docker || details.commands?.isDocker == true {
            commandStyle = .dockerCommand
        } else {
            commandStyle = .buildAndStart
        }

        isFreePlan = trusted && details.plan == .free
        if trusted, service.type != .staticSite, let current = details.plan, current != .free {
            var choices = Self.paidPlans
            // A legacy or custom plan still shows as itself rather than as a blank picker.
            if !choices.contains(current) { choices.insert(current, at: 0) }
            planChoices = choices
        } else {
            planChoices = []
        }

        let commands = details.commands
        original = Fields(
            name: service.name,
            branch: service.branch ?? "",
            isAutoDeployEnabled: service.isAutoDeployEnabled,
            plan: details.plan,
            buildCommand: commands?.buildCommand ?? "",
            startCommand: (commandStyle == .dockerCommand ? commands?.dockerCommand : commands?.startCommand) ?? ""
        )
        fields = original
    }

    /// The current paid instance types. Free isn't offered: Render's API answers "Cannot change
    /// between free and paid plans", so a paid service can only move between these.
    static let paidPlans: [Components.Schemas.Plan] = [.starter, .standard, .pro, .proPlus, .proMax, .proUltra]

    private var trimmedName: String { fields.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBranch: String { fields.branch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBuild: String { fields.buildCommand.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedStart: String { fields.startCommand.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Both sides are compared trimmed: Render can hand back a command ending in a newline, and an
    /// untouched field must not count as changed and get sent, overwriting a newer value.
    private static func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameChanged: Bool { trimmedName != Self.trimmed(original.name) }
    private var branchChanged: Bool { isRepoBacked && trimmedBranch != Self.trimmed(original.branch) }
    private var autoDeployChanged: Bool { isRepoBacked && fields.isAutoDeployEnabled != original.isAutoDeployEnabled }
    var planChanged: Bool { !planChoices.isEmpty && fields.plan != original.plan }
    private var buildChanged: Bool {
        (commandStyle == .buildOnly || commandStyle == .buildAndStart) && trimmedBuild != Self.trimmed(original.buildCommand)
    }
    private var startChanged: Bool {
        (commandStyle == .buildAndStart || commandStyle == .dockerCommand) && trimmedStart != Self.trimmed(original.startCommand)
    }
    /// Command changes are saved now but only used by the next deploy.
    var commandsChanged: Bool { buildChanged || startChanged }

    var hasChanges: Bool {
        nameChanged || branchChanged || autoDeployChanged || planChanged || commandsChanged
    }

    /// The same edits on top of `service` as reloaded after a failed save. Render can apply part of
    /// a rejected PATCH, so the reloaded values become the baseline: a field the user changed keeps
    /// their value, and an untouched one takes the reloaded value.
    func rebased(onto service: ServiceDetailModel) -> ServiceEdit {
        var next = ServiceEdit(service)
        if nameChanged { next.fields.name = fields.name }
        if next.isRepoBacked {
            if branchChanged { next.fields.branch = fields.branch }
            if autoDeployChanged { next.fields.isAutoDeployEnabled = fields.isAutoDeployEnabled }
        }
        if planChanged, let plan = fields.plan, next.planChoices.contains(plan) { next.fields.plan = plan }
        if next.commandStyle == commandStyle {
            if buildChanged { next.fields.buildCommand = fields.buildCommand }
            if startChanged { next.fields.startCommand = fields.startCommand }
        }
        return next
    }

    /// Why Save is unavailable, or `nil` when it can save. Render accepts a blank name and branch,
    /// and neither leaves a working service, so the app refuses them itself.
    var problem: String? {
        if trimmedName.isEmpty { return "A service needs a name." }
        if branchChanged && trimmedBranch.isEmpty { return "A service built from a repo needs a branch." }
        if startChanged && commandStyle == .buildAndStart && trimmedStart.isEmpty {
            return "A service needs a start command."
        }
        return nil
    }

    /// The PATCH body, or `nil` when there is nothing valid to send.
    var requestBody: Components.Schemas.ServicePATCH? {
        guard hasChanges, problem == nil else { return nil }
        var body = Components.Schemas.ServicePATCH()
        if nameChanged { body.name = trimmedName }
        if branchChanged { body.branch = trimmedBranch }
        if autoDeployChanged { body.autoDeploy = fields.isAutoDeployEnabled ? .yes : .no }
        body.serviceDetails = serviceDetails
        return body
    }

    private var envSpecificDetails: Components.Schemas.EnvSpecificDetailsPATCH? {
        switch commandStyle {
        case .buildAndStart where buildChanged || startChanged:
            .NativeEnvironmentDetailsPATCH(.init(
                buildCommand: buildChanged ? trimmedBuild : nil,
                startCommand: startChanged ? trimmedStart : nil
            ))
        case .dockerCommand where startChanged:
            .DockerDetailsPATCH(.init(dockerCommand: trimmedStart))
        default:
            nil
        }
    }

    private var serviceDetails: Components.Schemas.ServicePATCH.ServiceDetailsPayload? {
        let plan = planChanged ? fields.plan : nil
        let paidPlan = plan.flatMap { Components.Schemas.PaidPlan(rawValue: $0.rawValue) }
        let env = envSpecificDetails
        switch type {
        case .staticSite:
            guard buildChanged else { return nil }
            return .StaticSiteDetailsPATCH(.init(buildCommand: trimmedBuild))
        case .webService:
            guard plan != nil || env != nil else { return nil }
            return .WebServiceDetailsPATCH(.init(envSpecificDetails: env, plan: plan))
        case .privateService:
            guard paidPlan != nil || env != nil else { return nil }
            return .PrivateServiceDetailsPATCH(.init(envSpecificDetails: env, plan: paidPlan))
        case .backgroundWorker:
            guard paidPlan != nil || env != nil else { return nil }
            return .BackgroundWorkerDetailsPATCH(.init(envSpecificDetails: env, plan: paidPlan))
        case .cronJob:
            guard paidPlan != nil || env != nil else { return nil }
            return .CronJobDetailsPATCH(.init(envSpecificDetails: env, plan: paidPlan))
        }
    }
}

extension Components.Schemas.Plan {
    /// "pro_plus" → "Pro Plus", matching the service screen's Plan row.
    var displayName: String { rawValue.replacingOccurrences(of: "_", with: " ").capitalized }
}
