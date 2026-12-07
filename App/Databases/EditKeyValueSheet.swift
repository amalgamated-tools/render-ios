import RenderAPI
import SwiftUI

/// Edits a Key Value instance's name, plan and eviction policy.
///
/// A plan change asks first, because it changes the bill.
struct EditKeyValueSheet: View {
    let save: (KeyValueEdit) async -> String?
    /// The instance as the screen now has it, read after a failed save, which reloads it.
    let current: () -> KeyValueDetailModel?

    @State private var edit: KeyValueEdit
    @State private var isSaving = false
    /// The last save's error, and the draft it was for. It stops showing once the draft changes,
    /// so it can't hide a newer problem with the edits.
    @State private var failure: (message: String, fields: KeyValueEdit.Fields)?
    @State private var isConfirmingCost = false
    @Environment(\.dismiss) private var dismiss

    init(instance: KeyValueDetailModel, current: @escaping () -> KeyValueDetailModel?, save: @escaping (KeyValueEdit) async -> String?) {
        self.save = save
        self.current = current
        _edit = State(initialValue: KeyValueEdit(instance))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $edit.fields.name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("editKeyValueName")
                }
                planSection
                Section {
                    Picker("Eviction Policy", selection: $edit.fields.policy) {
                        if edit.original.policy == nil {
                            Text("Unknown").tag(KeyValueEdit.Policy?.none)
                        }
                        ForEach(KeyValueEdit.Policy.allCases, id: \.self) { policy in
                            Text(policy.rawValue).monospaced().tag(Optional(policy))
                        }
                    }
                    .accessibilityIdentifier("editKeyValuePolicy")
                } footer: {
                    Text("What Render evicts when the instance runs out of memory. Changing the plan or eviction policy restarts the instance.")
                }
                if let message = shownFailure ?? edit.problem {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Instance")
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
                            if edit.planChanged { isConfirmingCost = true } else { submit() }
                        }
                        .disabled(!edit.hasChanges || edit.problem != nil)
                        .accessibilityIdentifier("editKeyValueSave")
                    }
                }
            }
            .confirmationDialog(
                "Change the plan to \(edit.fields.plan?.displayName ?? "")?",
                isPresented: $isConfirmingCost,
                titleVisibility: .visible
            ) {
                Button("Save Changes") { submit() }
            } message: {
                Text("This changes what the instance costs.")
            }
            .interactiveDismissDisabled(isSaving || edit.hasChanges)
            .disabled(isSaving)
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
                .accessibilityIdentifier("editKeyValuePlan")
            } footer: {
                Text("Changing the plan changes what this instance costs.")
            }
        } else {
            Section("Plan") {
                Text("The \(edit.currentPlanName) plan can't be changed from the app. Change it in the Render dashboard.")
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
                // The save reloaded the instance; Render may have kept part of the change.
                if let instance = current() { edit = edit.rebased(onto: instance) }
                failure = (message, edit.fields)
            } else {
                dismiss()
            }
        }
    }
}
