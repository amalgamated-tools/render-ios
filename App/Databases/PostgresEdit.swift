import Foundation
import RenderAPI

/// The Edit sheet's draft of a Postgres database's name, plan and disk size, and the
/// `PATCH /postgres/{id}` body it becomes.
///
/// Only the fields that differ from the database as loaded are sent, so a change someone made in
/// the dashboard after this screen loaded isn't overwritten with the old value.
struct PostgresEdit: Equatable, Sendable {
    typealias Plan = Components.Schemas.PostgresPATCHInput.PlanPayload

    /// Render only accepts Postgres disk sizes in multiples of this ("Database disk size must be a
    /// multiple of 5 GB", seen live).
    static let diskStepGB = 5

    struct Fields: Equatable, Sendable {
        var name: String
        var plan: Plan?
        var diskSizeGB: Int?
    }

    /// The plans the picker offers, the current one included. Empty when the plan can't be edited
    /// from the app: a free, legacy or custom plan, which only the dashboard moves.
    let planChoices: [Plan]
    /// The current plan's display name, for the note shown when there are no choices.
    let currentPlanName: String
    /// Whether the disk size can be edited: the database reports one and doesn't autoscale it.
    let canEditDisk: Bool
    let isDiskAutoscalingEnabled: Bool
    let original: Fields
    var fields: Fields

    init(_ database: PostgresDetailModel) {
        let plan = Plan(rawValue: database.planRawValue)
        currentPlanName = database.planDisplayName
        planChoices = plan.map(Self.choices(for:)) ?? []
        isDiskAutoscalingEnabled = database.isDiskAutoscalingEnabled
        canEditDisk = database.diskSizeGB != nil && !database.isDiskAutoscalingEnabled
        original = Fields(name: database.name, plan: plan, diskSizeGB: database.diskSizeGB)
        fields = original
    }

    /// The plans a database on `plan` can move to: the other sizes in its family. Free, legacy and
    /// custom plans get none, since Render refuses moves between free and paid (seen live for
    /// services) and the families can't be assumed to mix.
    static func choices(for plan: Plan) -> [Plan] {
        let family = Self.family(of: plan)
        guard family != .other else { return [] }
        return Plan.allCases.filter { Self.family(of: $0) == family }
    }

    private enum Family { case tiered, compute, other }

    /// `basic_*`, `pro_<size>` and `accelerated_*` are the current instance types; `1c-2g` style
    /// names are the compute-sized ones. Everything else is free, legacy or custom.
    private static func family(of plan: Plan) -> Family {
        let raw = plan.rawValue
        if raw.hasPrefix("basic_") || raw.hasPrefix("accelerated_") { return .tiered }
        if raw.hasPrefix("pro_"), raw.hasSuffix("gb") { return .tiered }
        if raw.contains("c-") { return .compute }
        return .other
    }

    private var trimmedName: String { fields.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameChanged: Bool { trimmedName != original.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var planChanged: Bool { !planChoices.isEmpty && fields.plan != original.plan }
    var diskChanged: Bool { canEditDisk && fields.diskSizeGB != original.diskSizeGB }

    var hasChanges: Bool { nameChanged || planChanged || diskChanged }

    /// The disk size the sheet shows: the edited one, or the current one.
    var shownDiskSizeGB: Int? { fields.diskSizeGB ?? original.diskSizeGB }

    /// Grows the disk to the next multiple of `diskStepGB`, so a disk that isn't on a multiple (an
    /// older 1 GB one, say) lands on a size Render accepts rather than 6, 11, 16…
    mutating func growDisk() {
        guard canEditDisk, let size = shownDiskSizeGB else { return }
        fields.diskSizeGB = (size / Self.diskStepGB + 1) * Self.diskStepGB
    }

    /// Steps the disk back down a multiple of `diskStepGB`, never below its current size.
    mutating func shrinkDisk() {
        guard canEditDisk, let size = shownDiskSizeGB, let floor = original.diskSizeGB else { return }
        let next = ((size - 1) / Self.diskStepGB) * Self.diskStepGB
        fields.diskSizeGB = max(next, floor)
    }

    /// The same edits on top of `database` as reloaded after a failed save. Render can apply part of
    /// a rejected PATCH, so the reloaded values become the baseline: a field the user changed keeps
    /// their value, and an untouched one takes the reloaded value. Without this, changing a field
    /// back to its old value after Render had already applied the change would send nothing for it.
    func rebased(onto database: PostgresDetailModel) -> PostgresEdit {
        var next = PostgresEdit(database)
        if nameChanged { next.fields.name = fields.name }
        if planChanged, let plan = fields.plan, next.planChoices.contains(plan) { next.fields.plan = plan }
        if diskChanged, next.canEditDisk, let size = fields.diskSizeGB, let floor = next.original.diskSizeGB, size > floor {
            next.fields.diskSizeGB = size
        }
        return next
    }

    /// Why Save is unavailable, or `nil` when it can save.
    var problem: String? {
        if trimmedName.isEmpty { return "A database needs a name." }
        if diskChanged, let new = fields.diskSizeGB, let old = original.diskSizeGB, new < old {
            return "Render can only make a disk bigger."
        }
        if diskChanged, let new = fields.diskSizeGB, new % Self.diskStepGB != 0 {
            return "Render needs the disk size in multiples of \(Self.diskStepGB) GB."
        }
        return nil
    }

    /// The PATCH body, or `nil` when there is nothing valid to send.
    var requestBody: Components.Schemas.PostgresPATCHInput? {
        guard hasChanges, problem == nil else { return nil }
        var body = Components.Schemas.PostgresPATCHInput()
        if nameChanged { body.name = trimmedName }
        if planChanged { body.plan = fields.plan }
        if diskChanged { body.diskSizeGB = fields.diskSizeGB }
        return body
    }
}

extension Components.Schemas.PostgresPATCHInput.PlanPayload {
    /// "basic_1gb" → "Basic 1gb", matching the screen's Plan row.
    var displayName: String { datastorePlanDisplayName(rawValue) }
}
