import RenderAPI
import SwiftUI

/// Edits a build source's name and where it builds from. Stays open on a failed save, so the edits
/// aren't lost.
struct EditBuildSourceSheet: View {
    let save: (BuildSourceEdit) async -> String?

    @State private var edit: BuildSourceEdit
    @State private var isSaving = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(edit: BuildSourceEdit, save: @escaping (BuildSourceEdit) async -> String?) {
        self.save = save
        _edit = State(initialValue: edit)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                Section("Name") {
                    field("Name", \.name, id: "editBuildSourceName")
                }
                switch edit.kind {
                case .git(let isDocker):
                    Section("Source") {
                        field("Repository URL", \.repo, keyboard: .URL)
                        field("Branch", \.branch)
                        field("Root Directory", \.rootDir)
                    }
                    Section {
                        if isDocker {
                            field("Dockerfile Path", \.dockerfilePath, monospaced: true)
                            field("Docker Context", \.dockerContext, monospaced: true)
                        } else {
                            field("Build Command", \.buildCommand, monospaced: true)
                        }
                    } header: {
                        Text("Build")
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
                case .image:
                    Section("Source") {
                        field("Image URL", \.imageURL, keyboard: .URL, monospaced: true)
                    }
                }
                Section {
                    Text("Changes apply from the next build. Runtime can be changed on the Render Dashboard. Region can't be changed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            // The save sends a copy of the draft, so a field changed mid-save would be dropped.
            .disabled(isSaving)
            .navigationTitle("Edit Build Source")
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
                            isSaving = true
                            Task {
                                failure = await save(edit)
                                isSaving = false
                                if failure == nil { dismiss() }
                            }
                        }
                        .disabled(!edit.hasChanges || edit.problem != nil)
                        .accessibilityIdentifier("saveBuildSourceButton")
                    }
                }
            }
            .interactiveDismissDisabled(isSaving || edit.hasChanges)
        }
    }

    private func field(
        _ title: String,
        _ key: WritableKeyPath<BuildSourceEdit.Fields, String>,
        keyboard: UIKeyboardType = .default,
        monospaced: Bool = false,
        id: String? = nil
    ) -> some View {
        TextField(title, text: $edit.fields[dynamicMember: key])
            .font(monospaced ? .body.monospaced() : .body)
            .keyboardType(keyboard)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier(id ?? title)
    }

    private func globs(_ title: String, _ key: WritableKeyPath<BuildSourceEdit.Fields, String>) -> some View {
        TextField(title, text: $edit.fields[dynamicMember: key], axis: .vertical)
            .font(.callout.monospaced())
            .lineLimit(2...8)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }
}

/// Picks a service to deploy from a build source.
///
/// Static sites are left out: Render builds them from their own repo. A linked service can't be
/// detached from the app (see `BuildSourcesStore`), so the footer says so before the tap.
struct BuildSourceServicePicker: View {
    @State private var services: ServicesStore
    let store: BuildSourcesStore
    let buildSourceID: String

    @State private var pending: ServiceSummary?
    @Environment(\.dismiss) private var dismiss

    init(client: RenderClient, store: BuildSourcesStore, buildSourceID: String) {
        _services = State(initialValue: ServicesStore(client: client, ownerID: store.ownerID))
        self.store = store
        self.buildSourceID = buildSourceID
    }

    private var candidates: [ServiceSummary] {
        let linked = Set(store.source(id: buildSourceID)?.services.map(\.id) ?? [])
        return services.visibleServices.filter { $0.type != .staticSite && !linked.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let result = store.actionResult(for: buildSourceID), result.isFailure {
                    Label(result.message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if let message = services.errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        Button("Try Again") { Task { await services.retry() } }
                            .font(.subheadline)
                    }
                }
                Section {
                    ForEach(candidates) { service in
                        Button {
                            pending = service
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: service.type.systemImage)
                                    .foregroundStyle(service.type.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(service.name).font(.subheadline)
                                    Text(service.repo.map { "\(service.type.displayName) · builds from \($0)" } ?? service.type.displayName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isWriting)
                    }
                    if services.hasMore, services.errorMessage == nil {
                        // Keyed on the count: a page can add no candidates (all static sites or
                        // already linked), and the spinner then stays on screen without reappearing.
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .task(id: services.services.count) { await services.loadNextPage() }
                    }
                } footer: {
                    Text("A linked service stops building from its own repo or image and deploys what this build source builds. Moving it back is done on the Render Dashboard.")
                }
            }
            .navigationTitle("Link a Service")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $services.searchText, prompt: "Search services")
            .task {
                store.clearActionResult(for: buildSourceID)
                await services.refresh()
            }
            .overlay {
                if candidates.isEmpty, !services.isLoading, !services.hasMore, services.errorMessage == nil {
                    if services.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                        ContentUnavailableView {
                            Label("Nothing to Link", systemImage: "link")
                        } description: {
                            Text("Every service that can deploy from a build source is already linked to this one.")
                        }
                    } else {
                        ContentUnavailableView.search(text: services.searchText)
                    }
                }
            }
            .confirmationDialog(
                "Link \(pending?.name ?? "")?",
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                titleVisibility: .visible,
                presenting: pending
            ) { service in
                Button("Link Service") {
                    Task {
                        if await store.link(serviceID: service.id, serviceName: service.name, to: buildSourceID) {
                            dismiss()
                        }
                    }
                }
            } message: { service in
                Text("\(service.name) will deploy from this build source instead of its own source. The app can't undo this.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Links and unlinks env groups. Render doesn't report which groups a build source already has, so
/// every group offers both, and the footer says why.
struct BuildSourceEnvGroupsView: View {
    @State private var groups: EnvGroupsStore
    let store: BuildSourcesStore
    let buildSourceID: String

    @State private var pendingUnlink: EnvGroupSummary?

    init(client: RenderClient, store: BuildSourcesStore, buildSourceID: String) {
        _groups = State(initialValue: EnvGroupsStore(client: client, ownerID: store.ownerID))
        self.store = store
        self.buildSourceID = buildSourceID
    }

    var body: some View {
        List {
            if let result = store.actionResult(for: buildSourceID) {
                ConfigResultBanner(result: result, deployer: nil, deploy: {}, dismiss: { store.clearActionResult(for: buildSourceID) })
            }
            if let message = groups.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            Section {
                ForEach(groups.visibleGroups) { group in
                    HStack {
                        Text(group.name)
                        Spacer()
                        Menu {
                            Button("Link", systemImage: "link") {
                                Task { _ = await store.linkEnvGroup(id: group.id, name: group.name, to: buildSourceID) }
                            }
                            Button("Unlink", systemImage: "link.badge.minus", role: .destructive) {
                                pendingUnlink = group
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .disabled(store.isWriting)
                        .accessibilityLabel("Link or unlink \(group.name)")
                    }
                }
            } footer: {
                Text("A linked group's variables are available while this build source builds. Render doesn't report which groups are linked, so each one offers both.")
            }
        }
        .navigationTitle("Env Groups")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $groups.searchText, prompt: "Search env groups")
        .overlay {
            if groups.groups.isEmpty, !groups.isLoading, groups.errorMessage == nil {
                ContentUnavailableView("No Env Groups", systemImage: "square.stack.3d.up")
            }
        }
        .confirmationDialog(
            "Unlink \(pendingUnlink?.name ?? "")?",
            isPresented: .init(get: { pendingUnlink != nil }, set: { if !$0 { pendingUnlink = nil } }),
            titleVisibility: .visible,
            presenting: pendingUnlink
        ) { group in
            Button("Unlink", role: .destructive) {
                Task { _ = await store.unlinkEnvGroup(id: group.id, name: group.name, from: buildSourceID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { group in
            Text("Builds of this source stop getting \(group.name)'s variables, starting with the next build.")
        }
        .actionOutcomeFeedback(store.actionResult(for: buildSourceID))
        .task { await groups.load() }
        .refreshable { await groups.load() }
        .onDisappear { store.clearActionResult(for: buildSourceID) }
    }
}
