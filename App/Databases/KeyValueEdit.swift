import Foundation
import RenderAPI

/// The Edit sheet's draft of a Key Value instance's name, plan and eviction policy, and the
/// `PATCH /key-value/{id}` body it becomes.
///
/// Only the fields that differ from the instance as loaded are sent, so a change someone made in
/// the dashboard after this screen loaded isn't overwritten with the old value.
struct KeyValueEdit: Equatable, Sendable {
    typealias Plan = Components.Schemas.KeyValuePlan
    typealias Policy = Components.Schemas.MaxmemoryPolicy

    struct Fields: Equatable, Sendable {
        var name: String
        var plan: Plan?
        var policy: Policy?
    }

    /// The plans the picker offers, the current one included. Empty when the plan can't be edited
    /// from the app: a free or custom plan, which only the dashboard moves.
    let planChoices: [Plan]
    /// The current plan's display name, for the note shown when there are no choices.
    let currentPlanName: String
    let original: Fields
    var fields: Fields

    init(_ instance: KeyValueDetailModel) {
        let plan = Plan(rawValue: instance.planRawValue)
        currentPlanName = instance.planDisplayName
        planChoices = plan.map(Self.choices(for:)) ?? []
        original = Fields(name: instance.name, plan: plan, policy: instance.maxmemoryPolicy.flatMap(Policy.init(rawValue:)))
        fields = original
    }

    /// The plans an instance on `plan` can move to: the other sizes in its family. Free and custom
    /// plans get none, since Render refuses moves between free and paid (seen live for services).
    static func choices(for plan: Plan) -> [Plan] {
        let family = Self.family(of: plan)
        guard family != .other else { return [] }
        return Plan.allCases.filter { Self.family(of: $0) == family }
    }

    private enum Family { case named, sized, other }

    /// `starter` through `pro_plus` are the named tiers; `256mb`, `1g`… are the memory-sized ones.
    /// The two families can't be assumed to mix.
    private static func family(of plan: Plan) -> Family {
        switch plan {
        case .starter, .standard, .pro, .proPlus: .named
        case ._256mb, ._1g, ._5g, ._10g, ._20g, ._40g: .sized
        case .free, .custom: .other
        }
    }

    private var trimmedName: String { fields.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameChanged: Bool { trimmedName != original.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var planChanged: Bool { !planChoices.isEmpty && fields.plan != original.plan }
    var policyChanged: Bool { fields.policy != nil && fields.policy != original.policy }

    var hasChanges: Bool { nameChanged || planChanged || policyChanged }

    /// The same edits on top of `instance` as reloaded after a failed save. Render can apply part of
    /// a rejected PATCH, so the reloaded values become the baseline: a field the user changed keeps
    /// their value, and an untouched one takes the reloaded value.
    func rebased(onto instance: KeyValueDetailModel) -> KeyValueEdit {
        var next = KeyValueEdit(instance)
        if nameChanged { next.fields.name = fields.name }
        if planChanged, let plan = fields.plan, next.planChoices.contains(plan) { next.fields.plan = plan }
        if policyChanged { next.fields.policy = fields.policy }
        return next
    }

    /// Why Save is unavailable, or `nil` when it can save.
    var problem: String? {
        trimmedName.isEmpty ? "An instance needs a name." : nil
    }

    /// The PATCH body, or `nil` when there is nothing valid to send.
    var requestBody: Components.Schemas.KeyValuePATCHInput? {
        guard hasChanges, problem == nil else { return nil }
        var body = Components.Schemas.KeyValuePATCHInput()
        if nameChanged { body.name = trimmedName }
        if planChanged { body.plan = fields.plan }
        if policyChanged { body.maxmemoryPolicy = fields.policy }
        return body
    }
}

extension Components.Schemas.KeyValuePlan {
    /// "pro_plus" → "Pro Plus", matching the screen's Plan row.
    var displayName: String { datastorePlanDisplayName(rawValue) }
}
