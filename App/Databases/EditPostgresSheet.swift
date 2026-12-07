import RenderAPI
import SwiftUI

/// Edits a Postgres database's name, plan and disk size.
///
/// A plan or disk change asks first, because both change the bill, and Render can't shrink a disk
/// back afterwards.
struct EditPostgresSheet: View {
    let save: (PostgresEdit) async -> String?
    /// The database as the screen now has it, read after a failed save, which reloads it.
    let current: () -> PostgresDetailModel?

    @State private var edit: PostgresEdit
    @State private var isSaving = false
    /// The last save's error, and the draft it was for. It stops showing once the draft changes,
    /// so it can't hide a newer problem with the edits.
    @State private var failure: (message: String, fields: PostgresEdit.Fields)?
    @State private var isConfirmingCost = false
    @Environment(\.dismiss) private var dismiss

    init(database: PostgresDetailModel, current: @escaping () -> PostgresDetailModel?, save: @escaping (PostgresEdit) async -> String?) {
        self.save = save
        self.current = current
        _edit = State(initialValue: PostgresEdit(database))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $edit.fields.name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("editPostgresName")
                }
                planSection
                diskSection
                if let message = shownFailure ?? edit.problem {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Database")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") {
                            if edit.planChanged || edit.diskChanged { isConfirmingCost = true } else { submit() }
                        }
                        .disabled(!edit.hasChanges || edit.problem != nil)
                        .accessibilityIdentifier("editPostgresSave")
                    }
                }
            }
            .confirmationDialog(confirmationTitle, isPresented: $isConfirmingCost, titleVisibility: .visible) {
                Button("Save Changes") { submit() }
            } message: {
                Text(edit.diskChanged
                    ? "This changes what the database costs. A disk can't be made smaller again."
                    : "This changes what the database costs.")
            }
            .interactiveDismissDisabled(isSaving || edit.hasChanges)
            .disabled(isSaving)
        }
    }

    private var confirmationTitle: String {
        switch (edit.planChanged, edit.diskChanged) {
        case (true, true): "Change the plan and disk size?"
        case (true, false): "Change the plan to \(edit.fields.plan?.displayName ?? "")?"
        default: "Grow the disk to \(edit.fields.diskSizeGB ?? 0) GB?"
        }
    }

    @ViewBuilder
    private var planSection: some View {
        if !edit.planChoices.isEmpty {
            Section {
                Picker("Plan", selection: $edit.fields.plan) {
                    ForEach(edit.planChoices, id: \.self) { plan in
                        Text(plan.displayName).tag(Optional(plan))
                    }
                }
                .accessibilityIdentifier("editPostgresPlan")
            } footer: {
                Text("Changing the plan changes what this database costs.")
            }
        } else {
            Section("Plan") {
                Text("The \(edit.currentPlanName) plan can't be changed from the app. Change it in the Render dashboard.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var diskSection: some View {
        if edit.canEditDisk, let original = edit.original.diskSizeGB {
            Section {
                // Steps to multiples of 5 GB rather than from the current size, which may not be one.
                Stepper {
                    LabeledContent("Disk", value: "\(edit.shownDiskSizeGB ?? original) GB")
                } onIncrement: {
                    edit.growDisk()
                } onDecrement: {
                    edit.shrinkDisk()
                }
                .accessibilityIdentifier("editPostgresDisk")
            } footer: {
                Text("Render can only make a disk bigger, in steps of \(PostgresEdit.diskStepGB) GB.")
            }
        } else if edit.isDiskAutoscalingEnabled {
            Section("Disk") {
                Text("Render grows this disk automatically.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var shownFailure: String? {
        guard let failure, failure.fields == edit.fields else { return nil }
        return failure.message
    }

    private func submit() {
        isSaving = true
        failure = nil
        Task {
            let message = await save(edit)
            isSaving = false
            if let message {
                // The save reloaded the database; Render may have kept part of the change.
                if let database = current() { edit = edit.rebased(onto: database) }
                failure = (message, edit.fields)
            } else {
                dismiss()
            }
        }
    }
}
