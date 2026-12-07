import RenderAPI
import SwiftUI

/// The workspace's sandboxes and sandbox groups, presented from the account menu.
struct SandboxesView: View {
    @State private var store: SandboxesStore
    @Environment(\.dismiss) private var dismiss

    private let client: RenderClient
    private let ownerID: String

    init(client: RenderClient, ownerID: String) {
        self.client = client
        self.ownerID = ownerID
        _store = State(initialValue: SandboxesStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Show", selection: $store.showsTerminated) {
                        Text("Active").tag(false)
                        Text("Terminated").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                if store.hasLoaded {
                    sandboxesSection
                    groupsSection
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Sandboxes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: store.showsTerminated) { await store.load() }
            .refreshable { await store.load() }
        }
    }

    @ViewBuilder
    private var sandboxesSection: some View {
        Section("Sandboxes") {
            if let message = store.errorMessage {
                ErrorRow(message: message)
            }
            if let limit = store.truncatedAt {
                MoreOnRenderNote(limit: limit, noun: "sandboxes")
            }
            if store.sandboxes.isEmpty, store.errorMessage == nil {
                Text(store.showsTerminated ? "No terminated sandboxes." : "No active sandboxes. Sandboxes are created from code, with Render's SDK or API.")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.sandboxes) { sandbox in
                NavigationLink {
                    SandboxDetailView(client: client, ownerID: ownerID, sandbox: sandbox,
                                      groupName: store.group(for: sandbox)?.name,
                                      onUpdate: { store.replace($0) })
                } label: {
                    SandboxRow(sandbox: sandbox, groupName: store.group(for: sandbox)?.name)
                }
                // The loading, error and empty rows are cells too; UI tests wait for this one.
                .accessibilityIdentifier("sandboxRow")
            }
        }
    }

    @ViewBuilder
    private var groupsSection: some View {
        Section("Groups") {
            if let message = store.groupsErrorMessage {
                ErrorRow(message: message)
            }
            ForEach(store.groups) { group in
                NavigationLink {
                    SandboxGroupDetailView(client: client, ownerID: ownerID, group: group)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(group.name).lineLimit(1)
                            if group.isDefault {
                                Text("Default")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(group.region.capitalized)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("sandboxGroupRow")
            }
        }
    }
}

private struct ErrorRow: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.subheadline)
            .foregroundStyle(.orange)
    }
}

/// The outcome of the last sandbox action.
private struct SandboxActionBanner: View {
    let result: SandboxActionResult
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: result.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            Text(result.message)
                .font(.subheadline)
            Spacer()
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(result.isFailure ? .red : .green)
        .padding(.horizontal)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

private struct SandboxStatusChip: View {
    let status: String

    var body: some View {
        StatusChip(
            title: SandboxDisplay.statusName(status),
            systemImage: SandboxDisplay.statusImage(status),
            tint: SandboxDisplay.statusTint(status),
            isCompact: true,
            isActive: ["creating", "suspending", "resuming"].contains(status)
        )
    }
}

private struct ArtifactStatusChip: View {
    let status: String

    var body: some View {
        StatusChip(
            title: SandboxDisplay.humanized(status),
            systemImage: SandboxDisplay.artifactImage(status),
            tint: SandboxDisplay.artifactTint(status),
            isCompact: true,
            isActive: ["creating", "pending", "running"].contains(status)
        )
    }
}

private struct SandboxRow: View {
    let sandbox: Sandbox
    let groupName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(sandbox.displayName)
                    .lineLimit(1)
                Spacer(minLength: 0)
                SandboxStatusChip(status: sandbox.status)
            }
            Text([sandbox.plan, groupName].compactMap(\.self).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("Created " + sandbox.createdAt.formatted(.relative(presentation: .named)))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - A sandbox

/// One sandbox: status, settings and recent executions, with suspend and terminate.
struct SandboxDetailView: View {
    @State private var store: SandboxDetailStore
    @State private var isConfirmingSuspend = false
    @State private var isConfirmingTerminate = false

    private let title: String
    private let groupName: String?
    private let onUpdate: (Sandbox) -> Void

    init(client: RenderClient, ownerID: String, sandbox: Sandbox, groupName: String?,
         onUpdate: @escaping (Sandbox) -> Void = { _ in }) {
        self.title = sandbox.displayName
        self.groupName = groupName
        self.onUpdate = onUpdate
        _store = State(initialValue: SandboxDetailStore(client: client, ownerID: ownerID,
                                                        sandboxID: sandbox.id, initial: sandbox))
    }

    var body: some View {
        List {
            if let message = store.errorMessage {
                ErrorRow(message: message)
            }
            if let sandbox = store.sandbox {
                overview(sandbox)
                settings(sandbox)
            }
            executionsSection
            if let sandbox = store.sandbox, !sandbox.isTerminated {
                actionsSection(sandbox)
            }
        }
        .navigationTitle(store.sandbox?.displayName ?? title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
        .onDisappear { store.stopPolling() }
        .onChange(of: store.sandbox) { _, sandbox in
            if let sandbox { onUpdate(sandbox) }
        }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult {
                SandboxActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
        .confirmationDialog("Suspend \(store.sandbox?.displayName ?? title)?",
                            isPresented: $isConfirmingSuspend, titleVisibility: .visible) {
            Button("Suspend Sandbox") { Task { await store.suspend() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Render keeps its memory and disk, and resumes it when a client next connects. Running commands stop.")
        }
        .confirmationDialog("Terminate \(store.sandbox?.displayName ?? title)?",
                            isPresented: $isConfirmingTerminate, titleVisibility: .visible) {
            Button("Terminate Sandbox", role: .destructive) { Task { await store.terminate() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its memory and disk are deleted, and it can't be resumed. Snapshots taken from it stay.")
        }
    }

    @ViewBuilder
    private func overview(_ sandbox: Sandbox) -> some View {
        Section {
            HStack {
                Text("Status")
                Spacer()
                SandboxStatusChip(status: sandbox.status)
            }
            LabeledContent("Plan", value: sandbox.plan)
            LabeledContent("Region", value: sandbox.region.capitalized)
            if let groupName {
                LabeledContent("Group", value: groupName)
            }
            LabeledContent("Created") {
                Text(sandbox.createdAt, format: .relative(presentation: .named))
            }
            if let terminatedAt = sandbox.terminatedAt {
                LabeledContent("Terminated") {
                    Text(terminatedAt, format: .relative(presentation: .named))
                }
            }
        }
    }

    @ViewBuilder
    private func settings(_ sandbox: Sandbox) -> some View {
        Section {
            LabeledContent("Time Limit", value: SandboxDisplay.duration(seconds: sandbox.timeoutSeconds))
            LabeledContent("Idle Suspend", value: SandboxDisplay.duration(seconds: sandbox.idleTimeoutSeconds))
            LabeledContent("Network", value: SandboxDisplay.networkPolicyName(sandbox.networkPolicy))
            ForEach(sandbox.allowedDomains, id: \.self) { domain in
                Text(domain)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Settings")
        } footer: {
            Text("Render terminates the sandbox when the time limit runs out, and suspends it after the idle time.")
        }
    }

    @ViewBuilder
    private var executionsSection: some View {
        Section("Recent Executions") {
            if let message = store.executionsErrorMessage {
                ErrorRow(message: message)
            }
            if !store.hasLoadedExecutions {
                ProgressView().frame(maxWidth: .infinity)
            } else if store.executions.isEmpty, store.executionsErrorMessage == nil {
                Text("Nothing has run in this sandbox yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.executions) { execution in
                    NavigationLink {
                        SandboxExecutionView(store: store, executionID: execution.id)
                    } label: {
                        ExecutionRow(execution: execution)
                    }
                    .accessibilityIdentifier("sandboxExecutionRow")
                }
            }
        }
    }

    @ViewBuilder
    private func actionsSection(_ sandbox: Sandbox) -> some View {
        Section {
            if sandbox.canSuspend {
                Button("Suspend Sandbox", systemImage: "pause.circle") {
                    isConfirmingSuspend = true
                }
                .disabled(store.isSaving)
            }
            Button("Terminate Sandbox", systemImage: "xmark.octagon", role: .destructive) {
                isConfirmingTerminate = true
            }
            .disabled(store.isSaving || !sandbox.canTerminate)
        } footer: {
            Text("New sandboxes are created from code. A suspended sandbox resumes when a client connects to it.")
        }
    }
}

private struct ExecutionRow: View {
    let execution: SandboxExecution

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(execution.command ?? SandboxDisplay.executionKind(execution))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if execution.isRunning {
                    StatusChip(title: "Running", systemImage: "arrow.triangle.2.circlepath",
                               tint: .blue, isCompact: true, isActive: true)
                }
            }
            HStack(spacing: 4) {
                Text(SandboxDisplay.executionKind(execution))
                Text("·")
                Text(execution.startedAt, format: .relative(presentation: .named))
                if let exitCode = execution.exitCode {
                    Text("· exit \(exitCode)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// One execution, read by ID so it stays after newer executions push it out of the sandbox's
/// recent list, with a way to stop a running command.
private struct SandboxExecutionView: View {
    let store: SandboxDetailStore
    let executionID: String
    @State private var isConfirmingStop = false

    private var execution: SandboxExecution? {
        store.execution(executionID)
    }

    var body: some View {
        List {
            if let message = store.executionErrorMessages[executionID] {
                ErrorRow(message: message)
            }
            if let execution {
                Section {
                    if let command = execution.command {
                        Text(command)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text(SandboxDisplay.executionKind(execution))
                }
                Section {
                    LabeledContent("Started") {
                        Text(execution.startedAt.formatted(date: .abbreviated, time: .standard))
                    }
                    if let stoppedAt = execution.stoppedAt {
                        LabeledContent("Ended") {
                            Text(stoppedAt.formatted(date: .abbreviated, time: .standard))
                        }
                        LabeledContent("Duration") {
                            Text(Duration.seconds(stoppedAt.timeIntervalSince(execution.startedAt))
                                .formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .abbreviated,
                                                  maximumUnitCount: 2)))
                        }
                    } else {
                        LabeledContent("Ended", value: "Still running")
                    }
                    if let exitCode = execution.exitCode {
                        LabeledContent("Exit Code", value: String(exitCode))
                    }
                    LabeledContent("ID") {
                        Text(execution.id).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if execution.canStop {
                    Section {
                        Button("Stop Execution", systemImage: "stop.circle", role: .destructive) {
                            isConfirmingStop = true
                        }
                        .disabled(store.stoppingExecutionID != nil || store.isSaving)
                    } footer: {
                        Text("Stops this command. The sandbox keeps running.")
                    }
                }
            } else if store.executionErrorMessages[executionID] == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Execution")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadExecution(executionID) }
        .refreshable { await store.loadExecution(executionID) }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult {
                SandboxActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
        .confirmationDialog("Stop this execution?", isPresented: $isConfirmingStop, titleVisibility: .visible) {
            Button("Stop Execution", role: .destructive) {
                guard let execution else { return }
                Task { await store.stop(execution) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - A group

/// One sandbox group: its details, snapshots and builds, with deleting a snapshot or build.
struct SandboxGroupDetailView: View {
    @State private var store: SandboxGroupDetailStore
    private let title: String

    init(client: RenderClient, ownerID: String, group: SandboxGroup) {
        self.title = group.name
        _store = State(initialValue: SandboxGroupDetailStore(client: client, ownerID: ownerID,
                                                             groupID: group.id, initial: group))
    }

    var body: some View {
        List {
            if let message = store.errorMessage {
                ErrorRow(message: message)
            }
            if let group = store.group {
                Section {
                    LabeledContent("Region", value: group.region.capitalized)
                    LabeledContent("Default Group", value: group.isDefault ? "Yes" : "No")
                    LabeledContent("Concurrency Limit", value: group.concurrencyLimit.formatted())
                    LabeledContent("Created") {
                        Text(group.createdAt, format: .relative(presentation: .named))
                    }
                }
            }
            snapshotsSection
            buildsSection
        }
        .navigationTitle(store.group?.name ?? title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult {
                SandboxActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
    }

    @ViewBuilder
    private var snapshotsSection: some View {
        Section("Snapshots") {
            if let message = store.snapshotsErrorMessage {
                ErrorRow(message: message)
            }
            if let limit = store.snapshotsTruncatedAt {
                MoreOnRenderNote(limit: limit, noun: "snapshots")
            }
            if !store.hasLoadedSnapshots {
                ProgressView().frame(maxWidth: .infinity)
            } else if store.snapshots.isEmpty, store.snapshotsErrorMessage == nil {
                Text("No snapshots.").foregroundStyle(.secondary)
            } else {
                ForEach(store.snapshots) { snapshot in
                    NavigationLink {
                        SandboxSnapshotView(store: store, initial: snapshot)
                    } label: {
                        ArtifactRow(name: snapshot.displayName, status: snapshot.status,
                                    detail: SandboxDisplay.humanized(snapshot.kind) + " · " + snapshot.plan,
                                    date: snapshot.requestedAt)
                    }
                    .accessibilityIdentifier("sandboxSnapshotRow")
                }
            }
        }
    }

    @ViewBuilder
    private var buildsSection: some View {
        Section("Builds") {
            if let message = store.buildsErrorMessage {
                ErrorRow(message: message)
            }
            if let limit = store.buildsTruncatedAt {
                MoreOnRenderNote(limit: limit, noun: "builds")
            }
            if !store.hasLoadedBuilds {
                ProgressView().frame(maxWidth: .infinity)
            } else if store.builds.isEmpty, store.buildsErrorMessage == nil {
                Text("No builds.").foregroundStyle(.secondary)
            } else {
                ForEach(store.builds) { build in
                    NavigationLink {
                        SandboxBuildView(store: store, initial: build)
                    } label: {
                        ArtifactRow(name: build.name, status: build.status, detail: build.source, date: build.createdAt)
                    }
                    .accessibilityIdentifier("sandboxBuildRow")
                }
            }
        }
    }
}

private struct ArtifactRow: View {
    let name: String
    let status: String
    let detail: String
    let date: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(name).lineLimit(1)
                Spacer(minLength: 0)
                ArtifactStatusChip(status: status)
            }
            Text(detail)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(date, format: .relative(presentation: .named))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct SandboxSnapshotView: View {
    let store: SandboxGroupDetailStore
    let initial: SandboxSnapshot
    @State private var isConfirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    /// Re-read by ID on opening and refresh, so the status is current.
    private var snapshot: SandboxSnapshot {
        store.snapshot(initial.id) ?? initial
    }

    var body: some View {
        List {
            if let message = store.artifactErrorMessages[initial.id] {
                ErrorRow(message: message)
            }
            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    ArtifactStatusChip(status: snapshot.status)
                }
                if let error = snapshot.error {
                    Text(error).foregroundStyle(.red)
                }
                LabeledContent("Kind", value: SandboxDisplay.humanized(snapshot.kind))
                LabeledContent("Plan", value: snapshot.plan)
                if let size = snapshot.sizeBytes {
                    LabeledContent("Size", value: size.formatted(.byteCount(style: .file)))
                }
                LabeledContent("Taken") {
                    Text((snapshot.capturedAt ?? snapshot.requestedAt).formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("Expires") {
                    Text(snapshot.expiresAt.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Section {
                LabeledContent("Snapshot ID") {
                    Text(snapshot.id).font(.caption.monospaced()).textSelection(.enabled)
                }
                LabeledContent("From Sandbox") {
                    Text(snapshot.sourceSandboxID).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Section {
                Button("Delete Snapshot", systemImage: "trash", role: .destructive) {
                    isConfirmingDelete = true
                }
                .disabled(store.deletingID != nil)
            }
        }
        .navigationTitle(snapshot.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadSnapshot(initial.id) }
        .refreshable { await store.loadSnapshot(initial.id) }
        .confirmationDialog("Delete \(snapshot.displayName)?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Snapshot", role: .destructive) {
                Task { if await store.delete(snapshot) { dismiss() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New sandboxes can no longer start from it. Sandboxes already started from it keep running.")
        }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult, result.isFailure {
                SandboxActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
    }
}

private struct SandboxBuildView: View {
    let store: SandboxGroupDetailStore
    let initial: SandboxBuild
    @State private var isConfirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    /// Re-read by ID on opening and refresh, so the status and failure details are current.
    private var build: SandboxBuild {
        store.build(initial.id) ?? initial
    }

    var body: some View {
        List {
            if let message = store.artifactErrorMessages[initial.id] {
                ErrorRow(message: message)
            }
            Section {
                HStack {
                    Text("Status")
                    Spacer()
                    ArtifactStatusChip(status: build.status)
                }
                if let summary = build.failureSummary {
                    Text(summary).foregroundStyle(.red)
                }
                if let reason = build.failureReason {
                    Text(reason)
                        .font(build.failureSummary == nil ? .body : .callout)
                        .foregroundStyle(build.failureSummary == nil ? .red : .secondary)
                        .textSelection(.enabled)
                }
                LabeledContent("Started") {
                    Text(build.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                if let finishedAt = build.finishedAt {
                    LabeledContent("Finished") {
                        Text(finishedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
            Section("Source Image") {
                Text(build.source)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                Text(build.sourceDigest)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Section {
                LabeledContent("Build ID") {
                    Text(build.id).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Section {
                Button("Delete Build", systemImage: "trash", role: .destructive) {
                    isConfirmingDelete = true
                }
                .disabled(store.deletingID != nil)
            }
        }
        .navigationTitle(build.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadBuild(initial.id) }
        .refreshable { await store.loadBuild(initial.id) }
        .confirmationDialog("Delete \(build.name)?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Build", role: .destructive) {
                Task { if await store.delete(build) { dismiss() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New sandboxes can no longer use this image. Other builds named \(build.name) stay.")
        }
        .safeAreaInset(edge: .bottom) {
            if let result = store.actionResult, result.isFailure {
                SandboxActionBanner(result: result) { store.dismissActionResult() }
            }
        }
        .actionOutcomeFeedback(store.actionResult)
    }
}
