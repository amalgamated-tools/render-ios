import RenderAPI
import SwiftUI

/// The workspace's build sources, pushed from the workspace screen. Read-only: see
/// ``BuildSourcesStore`` for why.
struct BuildSourcesView: View {
    @State private var store: BuildSourcesStore
    private let client: RenderClient

    init(client: RenderClient, ownerID: String) {
        self.client = client
        _store = State(initialValue: BuildSourcesStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        List {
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
                        description: Text("Build sources let several services deploy from one build. Ones you create on Render appear here.")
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
        .task { await store.load() }
        .refreshable { await store.load() }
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
    private let buildSourceID: String

    init(store: BuildSourcesStore, client: RenderClient, buildSourceID: String) {
        self.store = store
        self.buildSourceID = buildSourceID
        _builds = State(initialValue: BuildsStore(client: client, buildSourceID: buildSourceID))
    }

    var body: some View {
        List {
            if let source = store.source(id: buildSourceID) {
                originSection(source)
                servicesSection(source)
                buildsSection
            } else {
                ContentUnavailableView("Build Source Deleted", systemImage: "trash")
            }
        }
        .navigationTitle(store.source(id: buildSourceID)?.name ?? "Build Source")
        .navigationBarTitleDisplayMode(.inline)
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
                    BuildRow(build: build)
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

private struct BuildRow: View {
    let build: BuildSourceBuild

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                if let url = build.commitURL {
                    Link(build.title, destination: url).font(.body.monospaced())
                } else {
                    Text(build.title).font(.body.monospaced())
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let status = build.status {
                Label(status.title, systemImage: symbol(status))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(color(status))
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

    private func symbol(_ status: BuildSourceBuild.Status) -> String {
        switch status {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .canceled: "slash.circle"
        case .inProgress, .created: "clock"
        case .other: "questionmark.circle"
        }
    }

    private func color(_ status: BuildSourceBuild.Status) -> Color {
        switch status {
        case .succeeded: .green
        case .failed: .red
        case .inProgress, .created: .blue
        case .canceled, .other: .secondary
        }
    }
}
