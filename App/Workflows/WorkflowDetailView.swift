import RenderAPI
import SwiftUI

/// One workflow: where its code comes from, the tasks and flows its current version registered, and
/// its versions, newest first.
struct WorkflowDetailView: View {
    @State private var store: WorkflowDetailStore
    @State private var runCounts: WorkflowRunCountsStore
    @State private var isRenaming = false
    @State private var draftName = ""
    @State private var isConfirmingDelete = false
    @Environment(\.dismiss) private var dismiss
    private let client: RenderClient

    /// - Parameters:
    ///   - onChange: Handed the renamed workflow, so the list behind this screen stays current.
    ///   - onDelete: Handed the workflow once Render has deleted it. The screen then closes.
    init(
        client: RenderClient,
        workflow: WorkflowSummary,
        onChange: @escaping (WorkflowSummary) -> Void = { _ in },
        onDelete: @escaping (WorkflowSummary) -> Void = { _ in }
    ) {
        self.client = client
        _store = State(initialValue: WorkflowDetailStore(
            client: client, workflow: workflow, onChange: onChange, onDelete: onDelete
        ))
        _runCounts = State(initialValue: WorkflowRunCountsStore(client: client, workflowID: workflow.id))
    }

    private var workflow: WorkflowSummary { store.workflow }

    var body: some View {
        List {
            if let message = store.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if let note = MoreOnRenderNote(limit: store.truncatedAt, truncated: store.truncatedLists) {
                note
            }
            detailsSection
            runCountsSection
            Section {
                NavigationLink {
                    TaskRunsView(client: client, scope: .workflow(id: workflow.id), title: "All Task Runs")
                } label: {
                    Label("All Task Runs", systemImage: "list.bullet.rectangle")
                }
                NavigationLink {
                    FlowRunsView(client: client, scope: .workflow(id: workflow.id), title: "All Flow Runs")
                } label: {
                    Label("All Flow Runs", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
            entriesSection("Tasks", entries: store.tasks, empty: "No tasks in this version.")
            entriesSection("Flows", entries: store.flows, empty: "No flows in this version.")
            versionsSection
            Section {
                Button("Delete Workflow", systemImage: "trash", role: .destructive) {
                    isConfirmingDelete = true
                }
                .disabled(store.isSaving)
            }
        }
        .navigationTitle(workflow.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Rename Workflow", systemImage: "pencil") {
                    draftName = workflow.name
                    isRenaming = true
                }
                .disabled(store.isSaving)
            }
        }
        .renameAlert(
            "Rename Workflow", isPresented: $isRenaming, name: $draftName,
            message: "The slug stays \(workflow.slug), so code that starts its tasks keeps working."
        ) {
            Task { await store.rename(to: draftName) }
        }
        .sheet(isPresented: $isConfirmingDelete) {
            DeleteByNameSheet(
                title: "Delete Workflow",
                name: workflow.name,
                explanation: "This can't be undone. Code that starts this workflow's tasks or flows by \(workflow.slug)/… will fail once it's gone."
            ) { await store.delete() }
        }
        .onChange(of: store.isDeleted) { _, isDeleted in
            if isDeleted { dismiss() }
        }
        .refreshable { await load() }
        .task { await load() }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult {
                ProjectActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
    }

    private func load() async {
        async let detail: Void = store.load()
        async let counts: Void = runCounts.load()
        _ = await (detail, counts)
    }

    /// Finished runs over the last week. Render counts per workflow and includes flow runs, so the
    /// footer says so rather than calling them task runs.
    @ViewBuilder
    private var runCountsSection: some View {
        Section {
            if let counts = runCounts.counts {
                LabeledContent("Succeeded", value: counts.succeeded.formatted())
                LabeledContent("Failed") {
                    Text(counts.failed.formatted())
                        .foregroundStyle(counts.failed > 0 ? .red : .secondary)
                }
            }
            if let message = runCounts.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            } else if runCounts.counts == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        } header: {
            Text("Finished Runs, Last \(WorkflowRunCountsStore.days) Days")
        } footer: {
            Text("Task and flow runs, counted by UTC day.")
        }
    }

    private var detailsSection: some View {
        Section {
            LabeledContent("Repository") {
                Text(workflow.repoDisplay)
                    .textSelection(.enabled)
            }
            if let branch = workflow.branch {
                LabeledContent("Branch", value: branch)
            }
            if let rootDir = workflow.rootDir {
                LabeledContent("Root Directory", value: rootDir)
            }
            LabeledContent("Runtime", value: workflow.runtime)
            LabeledContent("Region", value: workflow.region)
            command("Build Command", workflow.buildCommand)
            command("Run Command", workflow.runCommand)
            if let autoDeploy = workflow.autoDeploy {
                LabeledContent("Auto-Deploy", value: Self.autoDeployTitle(autoDeploy))
            }
        }
    }

    private func command(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private func entriesSection(_ title: String, entries: [WorkflowEntry], empty: String) -> some View {
        Section {
            ForEach(entries) { entry in
                if title == "Tasks" {
                    // Every version is named, since a bare slug only matches the latest version's runs.
                    NavigationLink {
                        TaskRunsView(
                            client: client,
                            scope: .task(slug: "\(workflow.slug)/\(entry.name)", versions: store.versions.map(\.name)),
                            title: entry.name
                        )
                    } label: {
                        Text(entry.name)
                            .font(.system(.body, design: .monospaced))
                    }
                } else {
                    // Same for flows: the slug covers every version's copy of the flow.
                    NavigationLink {
                        FlowRunsView(
                            client: client,
                            scope: .flow(slug: "\(workflow.slug)/\(entry.name)", versions: store.versions.map(\.name)),
                            title: entry.name
                        )
                    } label: {
                        Text(entry.name)
                            .font(.system(.body, design: .monospaced))
                    }
                }
            }
            if store.hasLoaded, entries.isEmpty {
                Text(empty)
                    .foregroundStyle(.secondary)
            } else if !store.hasLoaded, store.errorMessage == nil {
                ProgressView()
            }
        } header: {
            Text(entries.isEmpty ? title : "\(title) (\(entries.count))")
        } footer: {
            if let version = store.currentVersion, !entries.isEmpty {
                Text("From version \(version.name).")
            }
        }
    }

    private var versionsSection: some View {
        Section("Versions") {
            ForEach(store.versions) { version in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(version.name)
                                .font(.system(.body, design: .monospaced))
                            if version.id == store.currentVersion?.id {
                                MiniBadge(title: "Current", tint: .accentColor)
                            }
                        }
                        Text(version.createdAt, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    VersionStatusChip(status: version.status)
                }
            }
        }
    }

    private static func autoDeployTitle(_ raw: String) -> String {
        switch raw {
        case "commit": "On Commit"
        case "checksPass": "After CI Checks Pass"
        case "off": "Off"
        default: raw
        }
    }
}

private struct VersionStatusChip: View {
    let status: WorkflowVersionSummary.Status

    var body: some View {
        StatusChip(
            title: status.title,
            systemImage: status.isFailure ? "xmark.circle.fill"
                : status.isInProgress ? "hammer.fill" : "checkmark.circle.fill",
            tint: status.isFailure ? .red : status.isInProgress ? .orange : .green,
            isCompact: true,
            isActive: status.isInProgress
        )
    }
}
