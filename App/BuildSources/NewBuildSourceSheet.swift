import RenderAPI
import SwiftUI

/// Creates a build source from a git repo or an image. Stays open on a failed create, so the draft
/// isn't lost. Env vars, secret files and services are added on the new source's screen afterwards.
struct NewBuildSourceSheet: View {
    let store: BuildSourcesStore
    /// Called with the new source's ID once Render has made it.
    let onCreated: (String) -> Void
    /// Called when Render made the source but the app couldn't read it back, with what to tell the
    /// user once the sheet has closed.
    let onCreatedUnread: (String) -> Void

    @State private var draft = BuildSourceDraft()
    @State private var credentials: RegistryCredentialsStore
    @State private var isCreating = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(
        client: RenderClient,
        store: BuildSourcesStore,
        onCreated: @escaping (String) -> Void,
        onCreatedUnread: @escaping (String) -> Void
    ) {
        self.store = store
        self.onCreated = onCreated
        self.onCreatedUnread = onCreatedUnread
        _credentials = State(initialValue: RegistryCredentialsStore(client: client, ownerID: store.ownerID))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                Section {
                    field("Name", \.name, id: "newBuildSourceName")
                } header: {
                    Text("Name")
                } footer: {
                    if let taken = draft.nameProblem(existingNames: store.sources.map(\.name)) {
                        Text(taken).foregroundStyle(.orange)
                    }
                }
                Section {
                    Picker("Builds From", selection: $draft.kind) {
                        ForEach(BuildSourceDraft.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                switch draft.kind {
                case .git: gitSections
                case .image: imageSections
                }
            }
            // The create sends a copy of the draft, so a field changed mid-create would be dropped.
            .disabled(isCreating)
            .navigationTitle("New Build Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isCreating {
                        ProgressView()
                    } else {
                        Button("Create", action: create)
                            .disabled(draft.problem(existingNames: store.sources.map(\.name)) != nil)
                            .accessibilityIdentifier("createBuildSourceButton")
                    }
                }
            }
            .interactiveDismissDisabled(isCreating || draft != BuildSourceDraft())
            .task(id: draft.kind) {
                if draft.kind == .image, !credentials.hasLoaded { await credentials.load() }
            }
        }
    }

    @ViewBuilder private var gitSections: some View {
        Section {
            field("Repository URL", \.repo, keyboard: .URL, id: "newBuildSourceRepo")
            field("Branch", \.branch, prompt: "main")
            field("Root Directory", \.rootDir, prompt: "Repository root")
        } header: {
            Text("Source")
        } footer: {
            Text("Render's Git app must be able to see the repository.")
        }
        Section {
            Picker("Runtime", selection: $draft.runtime) {
                ForEach(BuildSourceDraft.Runtime.allCases, id: \.self) {
                    Text(BuildSource.title($0.rawValue)).tag($0)
                }
            }
            Picker("Region", selection: $draft.region) {
                ForEach(BuildSourceDraft.Region.allCases, id: \.self) {
                    Text(BuildSourceDraft.title($0)).tag($0)
                }
            }
            if draft.isDocker {
                field("Dockerfile Path", \.dockerfilePath, prompt: "./Dockerfile", monospaced: true)
                field("Docker Context", \.dockerContext, prompt: ".", monospaced: true)
            } else {
                field("Build Command", \.buildCommand, monospaced: true)
            }
        } header: {
            Text("Build")
        } footer: {
            Text("Runtime and region can't be changed from the app later.")
        }
        Section {
            globs("Watched paths", \.watchedPaths)
        } header: {
            Text("Watched Paths")
        } footer: {
            Text("One pattern per line. A commit starts a build only when it changes one of these. Leave empty to build on any change.")
        }
        Section {
            globs("Ignored paths", \.ignoredPaths)
        } header: {
            Text("Ignored Paths")
        } footer: {
            Text("One pattern per line. A commit that changes only these never starts a build.")
        }
    }

    @ViewBuilder private var imageSections: some View {
        Section("Source") {
            field("Image URL", \.imageURL, keyboard: .URL, monospaced: true, id: "newBuildSourceImage")
        }
        Section {
            Picker("Credential", selection: $draft.registryCredentialID) {
                Text("None (public image)").tag(String?.none)
                ForEach(credentials.credentials) { credential in
                    Text("\(credential.name) · \(credential.registry.title)").tag(Optional(credential.id))
                }
            }
            // The store counts a failed load as loaded, so switching back to Image won't retry it.
            if credentials.errorMessage != nil {
                Button("Try Again") { Task { await credentials.load() } }
            }
        } header: {
            Text("Registry Credential")
        } footer: {
            if let message = credentials.errorMessage {
                Text("Credentials couldn't be loaded: \(message)")
            } else {
                Text("Needed only for a private image.")
            }
        }
    }

    private func create() {
        isCreating = true
        Task {
            let result = await store.create(draft)
            isCreating = false
            switch result {
            case .success(let id):
                dismiss()
                onCreated(id)
            case .failure(let failure) where failure.isCreated:
                dismiss()
                onCreatedUnread(failure.message)
            case .failure(let failure):
                self.failure = failure.message
            }
        }
    }

    private func field(
        _ title: String,
        _ key: WritableKeyPath<BuildSourceDraft, String>,
        prompt: String? = nil,
        keyboard: UIKeyboardType = .default,
        monospaced: Bool = false,
        id: String? = nil
    ) -> some View {
        TextField(title, text: $draft[dynamicMember: key], prompt: prompt.map { Text("\(title) (\($0))") })
            .font(monospaced ? .body.monospaced() : .body)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier(id ?? title)
    }

    private func globs(_ title: String, _ key: WritableKeyPath<BuildSourceDraft, String>) -> some View {
        TextField(title, text: $draft[dynamicMember: key], axis: .vertical)
            .font(.callout.monospaced())
            .lineLimit(2...8)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }
}
