import RenderAPI
import SwiftUI

/// Edits a service's name, branch, auto-deploy, plan and commands. Instance count stays on the
/// Scale sheet, which already handles autoscaling.
///
/// A plan change asks first, because it changes the bill. Render records it as a plan change, not a
/// deploy (checked live), so nothing here promises a redeploy.
struct EditServiceSheet: View {
    let save: (ServiceEdit) async -> String?
    /// The service as the screen now has it, read after a failed save, which reloads it.
    let current: () -> ServiceDetailModel?

    @State private var edit: ServiceEdit
    @State private var isSaving = false
    /// The last save's error, and the draft it was for. It stops showing once the draft changes,
    /// so it can't hide a newer problem with the edits.
    @State private var failure: (message: String, fields: ServiceEdit.Fields)?
    @State private var isConfirmingPlan = false
    @Environment(\.dismiss) private var dismiss

    init(service: ServiceDetailModel, current: @escaping () -> ServiceDetailModel?, save: @escaping (ServiceEdit) async -> String?) {
        self.save = save
        self.current = current
        _edit = State(initialValue: ServiceEdit(service))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $edit.fields.name)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("editServiceName")
                }
                if edit.isRepoBacked {
                    Section {
                        TextField("Branch", text: $edit.fields.branch)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("editServiceBranch")
                        Toggle("Auto-Deploy", isOn: $edit.fields.isAutoDeployEnabled)
                            .accessibilityIdentifier("editServiceAutoDeploy")
                    } header: {
                        Text("Source")
                    } footer: {
                        Text("With auto-deploy on, Render deploys each new commit on this branch.")
                    }
                }
                if !edit.planChoices.isEmpty {
                    Section {
                        Picker("Plan", selection: $edit.fields.plan) {
                            ForEach(edit.planChoices, id: \.self) { plan in
                                Text(plan.displayName).tag(Optional(plan))
                            }
                        }
                    } footer: {
                        Text("Changing the plan changes what this service costs.")
                    }
                }
                if edit.isFreePlan {
                    Section("Plan") {
                        Text("A free service can't move to a paid plan from the app. Change its instance type in the Render dashboard.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                commandsSection
                if let message = shownFailure ?? edit.problem {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Edit Service")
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
                            if edit.planChanged { isConfirmingPlan = true } else { submit() }
                        }
                        .disabled(!edit.hasChanges || edit.problem != nil)
                        .accessibilityIdentifier("editServiceSave")
                    }
                }
            }
            .confirmationDialog(
                "Change the plan to \(edit.fields.plan?.displayName ?? "")?",
                isPresented: $isConfirmingPlan,
                titleVisibility: .visible
            ) {
                Button("Change Plan") { submit() }
            } message: {
                Text("This changes what the service costs.")
            }
            .interactiveDismissDisabled(isSaving || edit.hasChanges)
            .disabled(isSaving)
        }
    }

    @ViewBuilder
    private var commandsSection: some View {
        switch edit.commandStyle {
        case .none:
            EmptyView()
        case .buildOnly:
            Section {
                commandField("Build Command", text: $edit.fields.buildCommand)
            } header: {
                Text("Commands")
            } footer: {
                Text("Used from the next deploy.")
            }
        case .buildAndStart:
            Section {
                commandField("Build Command", text: $edit.fields.buildCommand)
                commandField("Start Command", text: $edit.fields.startCommand)
                    .accessibilityIdentifier("editServiceStartCommand")
            } header: {
                Text("Commands")
            } footer: {
                Text("Used from the next deploy.")
            }
        case .dockerCommand:
            Section {
                commandField("Docker Command", text: $edit.fields.startCommand)
            } header: {
                Text("Commands")
            } footer: {
                Text("Overrides the Dockerfile's command. Used from the next deploy.")
            }
        }
    }

    private func commandField(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text, axis: .vertical)
            .font(.body.monospaced())
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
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
                // The save reloaded the service; Render may have kept part of the change.
                if let service = current() { edit = edit.rebased(onto: service) }
                failure = (message, edit.fields)
            } else {
                dismiss()
            }
        }
    }
}
