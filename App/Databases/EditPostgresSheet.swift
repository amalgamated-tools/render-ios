import RenderAPI
import SwiftUI

/// Edits a Postgres database's name, plan and disk size.
///
/// A plan or disk change asks first, because both change the bill, and Render can't shrink a disk
/// back afterwards.
struct EditPostgresSheet: View {
    let save: (PostgresEdit) async -> String?

    @State private var edit: PostgresEdit
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var isConfirmingCost = false
    @Environment(\.dismiss) private var dismiss

    init(database: PostgresDetailModel, save: @escaping (PostgresEdit) async -> String?) {
        self.save = save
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
                if let message = errorMessage ?? edit.problem {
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
                Stepper(value: diskBinding(minimum: original), in: original...16_384, step: PostgresEdit.diskStepGB) {
                    LabeledContent("Disk", value: "\(edit.fields.diskSizeGB ?? original) GB")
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

    private func diskBinding(minimum: Int) -> Binding<Int> {
        Binding(get: { edit.fields.diskSizeGB ?? minimum }, set: { edit.fields.diskSizeGB = $0 })
    }

    private func submit() {
        isSaving = true
        errorMessage = nil
        Task {
            let failure = await save(edit)
            isSaving = false
            if let failure {
                errorMessage = failure
            } else {
                dismiss()
            }
        }
    }
}
