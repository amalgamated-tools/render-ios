import RenderAPI
import SwiftUI

/// The workspace's build sources, pushed from the workspace screen.
struct BuildSourcesView: View {
    @State private var store: BuildSourcesStore
    @State private var isCreating = false
    /// The source just created, opened once the sheet closes.
    @State private var createdID: String?
    /// Set when a create worked but Render's reply couldn't be read.
    @State private var createNotice: String?
    private let client: RenderClient

    init(client: RenderClient, ownerID: String) {
        self.client = client
        _store = State(initialValue: BuildSourcesStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        List {
            if let createNotice {
                Label(createNotice, systemImage: "checkmark.circle")
                    .font(.subheadline)
            }
            if store.hasLoaded {
                if let message = store.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if let limit = store.truncatedAt {
                    MoreOnRenderNote(limit: limit, noun: "build sources")
                }
                if store.sources.isEmpty, store.errorMessage == nil {
                    ContentUnavailableView(
                        "No Build Sources",
                        systemImage: "shippingbox",
                        description: Text("Build sources let several services deploy from one build. Tap + to create one.")
                    )
                }
                ForEach(store.sources) { source in
                    NavigationLink {
                        BuildSourceDetailView(store: store, client: client, buildSourceID: source.id)
                    } label: {
                        BuildSourceRow(source: source)
                    }
                    // The empty state is a cell too; UI tests wait for this one.
                    .accessibilityIdentifier("buildSourceRow")
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Build Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Build Source", systemImage: "plus") { isCreating = true }
                    .accessibilityIdentifier("newBuildSourceButton")
            }
        }
        .sheet(isPresented: $isCreating) {
            NewBuildSourceSheet(client: client, store: store) {
                createNotice = nil
                createdID = $0
            } onCreatedUnread: {
                createNotice = $0
            }
        }
        .navigationDestination(item: $createdID) { id in
            BuildSourceDetailView(store: store, client: client, buildSourceID: id)
        }
        .task { await store.load() }
        .refreshable {
            await store.load()
            if store.errorMessage == nil { createNotice = nil }
        }
    }
}

private struct BuildSourceRow: View {
    let source: BuildSource

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(source.name)
                .font(.headline)
            Text(source.originSummary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(servicesText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var servicesText: String {
        switch source.services.count {
        case 0: "No linked services"
        case 1: "1 linked service"
        case let count: "\(count) linked services"
        }
    }
}

/// One build source: where it builds from, the services deploying it, and its builds.
struct BuildSourceDetailView: View {
    let store: BuildSourcesStore
    @State private var builds: BuildsStore
    @State private var isConfirmingBuild = false
    @State private var editing: BuildSourceEdit?
    @State private var isDeleting = false
    @State private var isLinkingService = false
    private let client: RenderClient
    private let buildSourceID: String

    init(store: BuildSourcesStore, client: RenderClient, buildSourceID: String) {
        self.store = store
        self.client = client
        self.buildSourceID = buildSourceID
        _builds = State(initialValue: BuildsStore(client: client, buildSourceID: buildSourceID))
    }

    var body: some View {
        List {
            if let source = store.source(id: buildSourceID) {
                if let result = store.actionResult(for: buildSourceID) {
                    ConfigResultBanner(
                        result: result,
                        deployer: nil,
                        deploy: {},
                        dismiss: { store.clearActionResult(for: buildSourceID) }
                    )
                }
                if let result = builds.actionResult {
                    ConfigResultBanner(
                        result: result,
                        deployer: nil,
                        deploy: {},
                        dismiss: { builds.clearActionResult() }
                    )
                }
                originSection(source)
                configurationSection
                servicesSection(source)
                buildsSection
            } else {
                ContentUnavailableView("Build Source Deleted", systemImage: "trash")
            }
        }
        .navigationTitle(store.source(id: buildSourceID)?.name ?? "Build Source")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let source = store.source(id: buildSourceID) {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let edit = BuildSourceEdit(source) {
                            Button("Edit", systemImage: "pencil") { editing = edit }
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { isDeleting = true }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .disabled(store.isWriting)
                    .accessibilityIdentifier("buildSourceMenu")
                }
            }
            // Render builds only git build sources; an image one has nothing to build.
            if case .git = store.source(id: buildSourceID)?.origin {
                ToolbarItem(placement: .primaryAction) {
                    if builds.isTriggering {
                        ProgressView()
                    } else {
                        Button("Build", systemImage: "hammer") { isConfirmingBuild = true }
                            .accessibilityIdentifier("triggerBuildButton")
                    }
                }
            }
        }
        .sheet(isPresented: $isConfirmingBuild) {
            TriggerBuildSheet(serviceCount: store.source(id: buildSourceID)?.services.count ?? 0) { deploy, clearCache in
                Task { await builds.trigger(deploy: deploy, clearCache: clearCache) }
            }
        }
        .sheet(item: $editing) { edit in
            EditBuildSourceSheet(edit: edit) { await store.save($0) }
        }
        .sheet(isPresented: $isDeleting) {
            DeleteByNameSheet(
                title: "Delete Build Source",
                name: store.source(id: buildSourceID)?.name ?? "",
                explanation: "Deletes this build source, its builds and its build-time configuration. Render refuses while services still deploy from it."
            ) {
                await store.delete(id: buildSourceID)
            }
        }
        .sheet(isPresented: $isLinkingService) {
            BuildSourceServicePicker(client: client, store: store, buildSourceID: buildSourceID)
        }
        // Watched apart, so an earlier write's banner can't hide a later build's haptic.
        .actionOutcomeFeedback(store.actionResult(for: buildSourceID))
        .actionOutcomeFeedback(builds.actionResult)
        .onDisappear { store.clearActionResult(for: buildSourceID) }
        .task { await builds.load() }
        .refreshable {
            await store.load()
            await builds.load()
        }
    }

    @ViewBuilder
    private func originSection(_ source: BuildSource) -> some View {
        switch source.origin {
        case .git(let git):
            Section {
                LabeledContent("Repository") {
                    Text(git.repoDisplay)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                if let branch = git.branch { LabeledContent("Branch", value: branch) }
                if let rootDir = git.rootDir { LabeledContent("Root Directory", value: rootDir) }
                LabeledContent("Runtime", value: git.runtimeTitle)
                if let region = git.regionTitle { LabeledContent("Region", value: region) }
                if let buildCommand = git.buildCommand { codeRow("Build Command", buildCommand) }
                if let path = git.dockerfilePath { codeRow("Dockerfile", path) }
                if let context = git.dockerContext { codeRow("Docker Context", context) }
            } header: {
                Text("Source")
            }
            if !git.watchedPaths.isEmpty || !git.ignoredPaths.isEmpty {
                Section {
                    ForEach(git.watchedPaths, id: \.self) { path in
                        Label(path, systemImage: "eye").font(.callout.monospaced())
                    }
                    ForEach(git.ignoredPaths, id: \.self) { path in
                        Label(path, systemImage: "eye.slash").font(.callout.monospaced())
                    }
                } header: {
                    Text("Build Filters")
                } footer: {
                    Text("A commit starts a build only when it changes a watched path and no ignored one.")
                }
            }
        case .image(let url):
            Section("Source") {
                LabeledContent("Image") {
                    Text(url)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
        case .unknown:
            Section("Source") {
                Text("Render didn't say where this build source builds from.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Build-time configuration: the same screens a service's config uses, over this build source.
    /// Neither offers a deploy, since a change here needs a build first.
    private var configurationSection: some View {
        Section {
            NavigationLink {
                EnvVarsView(backend: .buildSource(client: client, buildSourceID: buildSourceID))
            } label: {
                Label("Environment Variables", systemImage: "key")
            }
            NavigationLink {
                SecretFilesView(backend: .buildSource(client: client, buildSourceID: buildSourceID))
            } label: {
                Label("Secret Files", systemImage: "doc.text")
            }
            NavigationLink {
                BuildSourceEnvGroupsView(client: client, store: store, buildSourceID: buildSourceID)
            } label: {
                Label("Env Groups", systemImage: "square.stack.3d.up")
            }
        } header: {
            Text("Build Configuration")
        } footer: {
            Text("Available while building. A change takes effect on the next build.")
        }
    }

    private func codeRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(.caption.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func servicesSection(_ source: BuildSource) -> some View {
        Section("Linked Services") {
            if source.services.isEmpty {
                Text("No services deploy from this build source.").foregroundStyle(.secondary)
            }
            ForEach(source.services) { service in
                Text(service.name)
            }
            Button("Link a Service", systemImage: "link") { isLinkingService = true }
                .disabled(store.isWriting)
                .accessibilityIdentifier("linkServiceButton")
        }
    }

    @ViewBuilder
    private var buildsSection: some View {
        Section {
            if let message = builds.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            if builds.hasLoaded {
                if builds.builds.isEmpty, builds.errorMessage == nil {
                    Text("No builds yet.").foregroundStyle(.secondary)
                }
                ForEach(builds.builds) { build in
                    NavigationLink {
                        BuildDetailView(build: build)
                    } label: {
                        BuildRow(build: build)
                    }
                }
                if builds.hasMore {
                    Button("Show More") { Task { await builds.loadMore() } }
                        .disabled(builds.isLoading)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        } header: {
            Text("Builds")
        }
    }
}

/// Confirms a build before starting it, since a build can deploy every linked service.
private struct TriggerBuildSheet: View {
    let serviceCount: Int
    let start: (BuildsStore.DeployScope, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var deploysServices = true
    @State private var clearsCache = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Deploy Linked Services", isOn: $deploysServices)
                        .accessibilityIdentifier("deployLinkedServicesToggle")
                } footer: {
                    Text(deploysServices
                        ? "When the build succeeds, linked services with autodeploy on deploy it. \(servicesNote)"
                        : "The build runs and no service deploys it.")
                }
                Section {
                    Toggle("Clear Build Cache", isOn: $clearsCache)
                } footer: {
                    Text("Builds from scratch. Slower, but can fix a build that fails because of a stale cache.")
                }
                Section {
                    Text("Builds the latest commit on the branch.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Start Build")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Build") {
                        start(deploysServices ? .autodeployOnly : .none, clearsCache)
                        dismiss()
                    }
                    .accessibilityIdentifier("confirmBuildButton")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var servicesNote: String {
        switch serviceCount {
        case 0: "No services are linked yet."
        case 1: "1 service is linked."
        default: "\(serviceCount) services are linked."
        }
    }
}

private struct BuildRow: View {
    let build: BuildSourceBuild

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(build.title).font(.body.monospaced())
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let status = build.status {
                Label(status.title, systemImage: status.symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(status.color)
            }
        }
    }

    private var detail: String {
        var parts = [build.createdAt.formatted(date: .abbreviated, time: .shortened)]
        if let duration = build.duration {
            parts.append(duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))
        }
        if build.assetsDeletedAt != nil { parts.append("Output deleted") }
        return parts.joined(separator: " · ")
    }
}

extension BuildSourceBuild.Status {
    fileprivate var symbol: String {
        switch self {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .canceled: "slash.circle"
        case .inProgress, .created: "clock"
        case .other: "questionmark.circle"
        }
    }

    fileprivate var color: Color {
        switch self {
        case .succeeded: .green
        case .failed: .red
        case .inProgress, .created: .blue
        case .canceled, .other: .secondary
        }
    }
}

/// One build, pushed from a build source's Builds list. Built from the list's data: Render's
/// single-build endpoint returns the same fields.
private struct BuildDetailView: View {
    let build: BuildSourceBuild

    var body: some View {
        List {
            Section {
                if let status = build.status {
                    LabeledContent("Status") {
                        Label(status.title, systemImage: status.symbol).foregroundStyle(status.color)
                    }
                }
                if let commit = build.commitID {
                    LabeledContent("Commit") {
                        Text(commit).font(.body.monospaced()).textSelection(.enabled)
                    }
                    if let url = build.commitURL {
                        Link("View Commit", destination: url)
                    }
                }
                if let runtime = build.runtime {
                    LabeledContent("Runtime", value: runtime)
                }
                if let ref = build.imageRef {
                    LabeledContent("Image Tag") { Text(ref).textSelection(.enabled) }
                }
                if let url = build.imageURL {
                    LabeledContent("Image") { Text(url).textSelection(.enabled) }
                }
                if let digest = build.imageDigest {
                    LabeledContent("Digest") {
                        Text(digest).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section("Timing") {
                LabeledContent("Created", value: build.createdAt.formatted(date: .abbreviated, time: .standard))
                if let started = build.startedAt {
                    LabeledContent("Started", value: started.formatted(date: .abbreviated, time: .standard))
                }
                if let finished = build.finishedAt {
                    LabeledContent("Finished", value: finished.formatted(date: .abbreviated, time: .standard))
                }
                if let duration = build.duration {
                    LabeledContent("Duration", value: duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))
                }
            }
            if let deleted = build.assetsDeletedAt {
                Section {
                    Label("Render deleted this build's output on \(deleted.formatted(date: .abbreviated, time: .shortened)), so services can no longer deploy it.", systemImage: "trash")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(build.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
