import RenderAPI
import SwiftUI

/// A service's event timeline: what Render did to this service and when.
///
/// The sequence is what matters on call: "server failed, deploy started, build failed" is a story
/// you can act on. Where Render says *why* something failed — out of memory, an exit code, an
/// eviction — that goes on the row too, and tapping it opens the event's full details.
struct ServiceEventsView: View {
    @State private var store: ServiceEventsStore
    private let client: RenderClient

    init(client: RenderClient, serviceID: String) {
        self.client = client
        _store = State(initialValue: ServiceEventsStore(client: client, serviceID: serviceID))
    }

    var body: some View {
        List {
            if let message = store.errorMessage, store.refreshFailed, !store.events.isEmpty {
                ListErrorRow(message: message) { await store.retry() }
            }
            ForEach(store.events) { event in
                NavigationLink {
                    EventDetailView(client: client, eventID: event.id, preview: event)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: event.type.systemImage)
                            .foregroundStyle(event.type.tint)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.type.displayName)
                                .font(.subheadline)
                            if let reason = event.reasonSummary {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                            Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if store.hasMore && (store.errorMessage == nil || store.refreshFailed) {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .onAppear { Task { await store.loadNextPage() } }
            }
            if let message = store.errorMessage, !store.refreshFailed, !store.events.isEmpty {
                ListErrorRow(message: message) { await store.retry() }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Events")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .task { if store.events.isEmpty { await store.refresh() } }
        .overlay { emptyState }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let message = store.errorMessage, store.events.isEmpty {
            ErrorStateView(subject: "events", message: message) { await store.refresh() }
        } else if store.events.isEmpty && store.isLoading {
            ProgressView()
        } else if store.events.isEmpty {
            ContentUnavailableView(
                "No Events",
                systemImage: "list.bullet.rectangle",
                description: Text("Nothing has happened to this service yet.")
            )
        }
    }
}

/// Display mapping for all 45 event types. Grouped by what the reader cares about — did something
/// break, is something moving, or is this just bookkeeping — rather than one bespoke label each.
extension Components.Schemas.ServiceEventWithCursor.EventPayload._TypePayload {
    var displayName: String {
        switch self {
        case .artifactFetchFailed: "Artifact fetch failed"
        case .artifactSourceChanged: "Artifact source changed"
        case .autoscalingConfigChanged: "Autoscaling config changed"
        case .autoscalingEnded: "Autoscaling ended"
        case .autoscalingStarted: "Autoscaling started"
        case .autoDeployDisabled: "Auto-deploy disabled"
        case .autoDeployEnabled: "Auto-deploy enabled"
        case .branchDeleted: "Branch deleted"
        case .buildEnded: "Build ended"
        case .buildStarted: "Build started"
        case .commitIgnored: "Commit ignored"
        case .cronJobRunEnded: "Cron run ended"
        case .cronJobRunStarted: "Cron run started"
        case .deployEnded: "Deploy ended"
        case .deployStarted: "Deploy started"
        case .diskCreated: "Disk created"
        case .diskUpdated: "Disk updated"
        case .diskDeleted: "Disk deleted"
        case .diskSnapshotRestored: "Disk snapshot restored"
        case .serviceDiskUsageHigh: "Disk usage high"
        case .serviceDiskUsageRecovered: "Disk usage recovered"
        case .imagePullFailed: "Image pull failed"
        case .initialDeployHookEnded: "Initial deploy hook ended"
        case .initialDeployHookStarted: "Initial deploy hook started"
        case .instanceCountChanged: "Instance count changed"
        case .jobRunEnded: "Job run ended"
        case .maintenanceModeEnabled: "Maintenance mode enabled"
        case .maintenanceModeUriUpdated: "Maintenance page updated"
        case .maintenanceEnded: "Maintenance ended"
        case .maintenanceStarted: "Maintenance started"
        case .pipelineMinutesExhausted: "Pipeline minutes exhausted"
        case .planChanged: "Plan changed"
        case .preDeployEnded: "Pre-deploy ended"
        case .preDeployStarted: "Pre-deploy started"
        case .serverAvailable: "Server available"
        case .serverFailed: "Server failed"
        case .serverHardwareFailure: "Server hardware failure"
        case .serverRestarted: "Server restarted"
        case .serviceResumed: "Service resumed"
        case .serviceSuspended: "Service suspended"
        case .suspenderAdded: "Suspender added"
        case .suspenderRemoved: "Suspender removed"
        case .zeroDowntimeRedeployEnded: "Zero-downtime redeploy ended"
        case .zeroDowntimeRedeployStarted: "Zero-downtime redeploy started"
        case .edgeCacheDisabled: "Edge cache disabled"
        case .edgeCacheEnabled: "Edge cache enabled"
        case .edgeCachePurged: "Edge cache purged"
        case .keyValueAvailable: "Key Value available"
        case .keyValueConfigRestart: "Restarted for a config change"
        case .keyValueUnhealthy: "Key Value unhealthy"
        case .postgresAvailable: "Postgres available"
        case .postgresBackupCompleted: "Backup completed"
        case .postgresBackupFailed: "Backup failed"
        case .postgresBackupStarted: "Backup started"
        case .postgresClusterLeaderChanged: "Cluster leader changed"
        case .postgresConnectionPoolChanged: "Connection pool changed"
        case .postgresConnectionPoolEnabledChanged: "Connection pooling toggled"
        case .postgresCreated: "Postgres created"
        case .postgresDiskAutoscalingEnabledChanged: "Disk autoscaling toggled"
        case .postgresDiskSizeChanged: "Disk size changed"
        case .postgresHaStatusChanged: "High availability changed"
        case .postgresPitrCheckpointCompleted: "Recovery checkpoint completed"
        case .postgresPitrCheckpointFailed: "Recovery checkpoint failed"
        case .postgresPitrCheckpointStarted: "Recovery checkpoint started"
        case .postgresReadReplicasChanged: "Read replicas changed"
        case .postgresReadReplicaStale: "Read replica stale"
        case .postgresRestarted: "Postgres restarted"
        case .postgresRestoreFailed: "Restore failed"
        case .postgresRestoreSucceeded: "Restore succeeded"
        case .postgresUnavailable: "Postgres unavailable"
        case .postgresUpgradeFailed: "Upgrade failed"
        case .postgresUpgradeStarted: "Upgrade started"
        case .postgresUpgradeSucceeded: "Upgrade succeeded"
        case .postgresWalArchiveFailed: "WAL archiving failed"
        case .workflowVersionEnded: "Workflow version ended"
        }
    }

    var systemImage: String {
        switch self {
        case .artifactFetchFailed, .imagePullFailed, .serverFailed, .serverHardwareFailure,
             .pipelineMinutesExhausted:
            "exclamationmark.octagon.fill"
        case .buildStarted, .buildEnded:
            "hammer"
        case .deployStarted, .deployEnded, .zeroDowntimeRedeployStarted, .zeroDowntimeRedeployEnded,
             .initialDeployHookStarted, .initialDeployHookEnded, .preDeployStarted, .preDeployEnded:
            "shippingbox"
        case .cronJobRunStarted, .cronJobRunEnded, .jobRunEnded:
            "clock.arrow.circlepath"
        case .serverAvailable:
            "checkmark.circle.fill"
        case .serverRestarted:
            "arrow.clockwise"
        case .serviceSuspended, .suspenderAdded:
            "pause.circle"
        case .serviceResumed, .suspenderRemoved:
            "play.circle"
        case .autoscalingStarted, .autoscalingEnded, .autoscalingConfigChanged, .instanceCountChanged:
            "arrow.up.arrow.down"
        case .maintenanceStarted, .maintenanceEnded, .maintenanceModeEnabled, .maintenanceModeUriUpdated:
            "wrench.and.screwdriver"
        case .diskCreated, .diskUpdated, .diskDeleted, .diskSnapshotRestored,
             .serviceDiskUsageHigh, .serviceDiskUsageRecovered:
            "externaldrive"
        case .branchDeleted, .commitIgnored, .autoDeployDisabled, .autoDeployEnabled,
             .artifactSourceChanged, .planChanged:
            "gearshape"
        case .postgresBackupFailed, .postgresPitrCheckpointFailed, .postgresRestoreFailed,
             .postgresUnavailable, .postgresUpgradeFailed, .postgresWalArchiveFailed,
             .postgresReadReplicaStale, .keyValueUnhealthy:
            "exclamationmark.octagon.fill"
        case .postgresAvailable, .keyValueAvailable, .postgresRestoreSucceeded, .postgresUpgradeSucceeded:
            "checkmark.circle.fill"
        case .postgresRestarted, .postgresClusterLeaderChanged, .keyValueConfigRestart:
            "arrow.clockwise"
        case .postgresBackupStarted, .postgresBackupCompleted, .postgresPitrCheckpointStarted,
             .postgresPitrCheckpointCompleted:
            "clock.arrow.circlepath"
        case .postgresDiskSizeChanged, .postgresDiskAutoscalingEnabledChanged:
            "externaldrive"
        case .postgresUpgradeStarted:
            "wrench.and.screwdriver"
        case .postgresCreated, .postgresConnectionPoolChanged, .postgresConnectionPoolEnabledChanged,
             .postgresHaStatusChanged, .postgresReadReplicasChanged, .edgeCacheEnabled,
             .edgeCacheDisabled, .edgeCachePurged:
            "gearshape"
        case .workflowVersionEnded:
            "shippingbox"
        }
    }

    /// Red for "look at this", green for recovery, orange for capacity/maintenance, gray otherwise.
    var tint: Color {
        switch self {
        case .artifactFetchFailed, .imagePullFailed, .serverFailed, .serverHardwareFailure,
             .pipelineMinutesExhausted, .serviceSuspended, .suspenderAdded:
            .red
        case .serverAvailable, .serviceResumed, .suspenderRemoved, .serviceDiskUsageRecovered:
            .green
        case .serviceDiskUsageHigh,
             .autoscalingStarted, .autoscalingEnded, .instanceCountChanged, .maintenanceStarted,
             .maintenanceEnded, .maintenanceModeEnabled, .maintenanceModeUriUpdated:
            .orange
        case .buildStarted, .buildEnded, .deployStarted, .deployEnded, .preDeployStarted,
             .preDeployEnded, .zeroDowntimeRedeployStarted, .zeroDowntimeRedeployEnded,
             .initialDeployHookStarted, .initialDeployHookEnded, .serverRestarted:
            .blue
        case .cronJobRunStarted, .cronJobRunEnded, .jobRunEnded, .diskCreated, .diskUpdated,
             .diskDeleted, .diskSnapshotRestored, .branchDeleted, .commitIgnored, .autoDeployDisabled, .autoDeployEnabled,
             .artifactSourceChanged, .planChanged, .autoscalingConfigChanged:
            .secondary
        case .postgresBackupFailed, .postgresPitrCheckpointFailed, .postgresRestoreFailed,
             .postgresUnavailable, .postgresUpgradeFailed, .postgresWalArchiveFailed, .keyValueUnhealthy:
            .red
        case .postgresAvailable, .keyValueAvailable, .postgresRestoreSucceeded, .postgresUpgradeSucceeded:
            .green
        case .postgresReadReplicaStale, .postgresUpgradeStarted, .postgresClusterLeaderChanged:
            .orange
        case .postgresRestarted, .workflowVersionEnded, .keyValueConfigRestart:
            .blue
        case .postgresBackupStarted, .postgresBackupCompleted, .postgresPitrCheckpointStarted,
             .postgresPitrCheckpointCompleted, .postgresCreated, .postgresConnectionPoolChanged,
             .postgresConnectionPoolEnabledChanged, .postgresDiskAutoscalingEnabledChanged,
             .postgresDiskSizeChanged, .postgresHaStatusChanged, .postgresReadReplicasChanged,
             .edgeCacheEnabled, .edgeCacheDisabled, .edgeCachePurged:
            .secondary
        }
    }
}
