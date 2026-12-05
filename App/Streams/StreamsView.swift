import RenderAPI
import SwiftUI

/// Where the workspace sends its logs and metrics, pushed from the workspace screen. Each stream and
/// override can be removed; setting them up stays on Render's dashboard, which tests the connection
/// and takes the token.
struct StreamsView: View {
    @State private var store: StreamsStore
    @State private var confirming: Removal?

    private enum Removal: Identifiable {
        case logStream
        case metricsStream
        case override(ResourceLogOverride)

        var id: String {
            switch self {
            case .logStream: "logs"
            case .metricsStream: "metrics"
            case .override(let override): override.resourceID
            }
        }
    }

    init(client: RenderClient, ownerID: String) {
        _store = State(initialValue: StreamsStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        List {
            if store.hasLoaded {
                logStreamSection
                metricsStreamSection
                overridesSection
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Log & Metrics Streams")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
        .safeAreaInset(edge: .bottom) { banner }
        .actionOutcomeFeedback(store.actionResult)
        .confirmationDialog(
            confirming.map(Self.title) ?? "",
            isPresented: .init(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible,
            presenting: confirming
        ) { removal in
            Button(Self.buttonTitle(removal), role: .destructive) {
                Task { await remove(removal) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text(message(for: removal))
        }
    }

    // MARK: - Sections

    private var logStreamSection: some View {
        Section {
            if let message = store.logStreamError {
                ErrorRow(message: message)
            }
            if let stream = store.logStream {
                LabeledContent("Endpoint") {
                    Text(stream.endpoint.isEmpty ? "None" : stream.endpoint)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                if let sends = stream.sendsPreviewLogs {
                    LabeledContent("Preview Environments", value: sends ? "Sent" : "Not sent")
                }
                Button("Remove Log Stream", role: .destructive) { confirming = .logStream }
                    .disabled(store.isSaving)
            } else if store.logStreamError == nil {
                Text("Not set up")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Log Stream")
        } footer: {
            Text("Render sends every service's logs here, except resources with an override below. Set it up on Render's dashboard.")
        }
    }

    private var metricsStreamSection: some View {
        Section {
            if let message = store.metricsStreamError {
                ErrorRow(message: message)
            }
            if let stream = store.metricsStream {
                LabeledContent("Provider", value: stream.provider.title)
                LabeledContent("URL") {
                    Text(stream.url)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                Button("Remove Metrics Stream", role: .destructive) { confirming = .metricsStream }
                    .disabled(store.isSaving)
            } else if store.metricsStreamError == nil {
                Text("Not set up")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Metrics Stream")
        } footer: {
            Text("Render sends the workspace's metrics here. Set it up on Render's dashboard.")
        }
    }

    private var overridesSection: some View {
        Section {
            if let message = store.overridesError {
                ErrorRow(message: message)
            }
            if store.mayHaveMoreOverrides {
                MoreOnRenderNote(limit: StreamsStore.overrideLimit, noun: "overrides", isCertain: false)
            }
            if store.overrides.isEmpty, store.overridesError == nil {
                Text("None")
                    .foregroundStyle(.secondary)
            }
            ForEach(store.overrides) { override in
                OverrideRow(override: override)
                    .swipeActions {
                        Button("Remove", role: .destructive) { confirming = .override(override) }
                            .disabled(store.isSaving)
                    }
            }
        } header: {
            Text("Resource Overrides")
        } footer: {
            Text("Resources whose logs go somewhere else, or nowhere. Swipe to put one back on the workspace log stream.")
        }
    }

    @ViewBuilder private var banner: some View {
        if let result = store.actionResult {
            HStack(spacing: 8) {
                Image(systemName: result.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                Text(result.message)
                    .font(.subheadline)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { store.dismissActionResult() }
                    .labelStyle(.iconOnly)
            }
            .padding(12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(result.isFailure ? .red : .green)
            .padding(.horizontal)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - Removing

    private func remove(_ removal: Removal) async {
        switch removal {
        case .logStream: await store.removeLogStream()
        case .metricsStream: await store.removeMetricsStream()
        case .override(let override): await store.removeOverride(override)
        }
    }

    private static func title(_ removal: Removal) -> String {
        switch removal {
        case .logStream: "Remove the log stream?"
        case .metricsStream: "Remove the metrics stream?"
        case .override(let override): "Remove the override for \(override.displayName)?"
        }
    }

    private static func buttonTitle(_ removal: Removal) -> String {
        switch removal {
        case .logStream: "Remove Log Stream"
        case .metricsStream: "Remove Metrics Stream"
        case .override: "Remove Override"
        }
    }

    private func message(for removal: Removal) -> String {
        switch removal {
        case .logStream:
            "Render stops sending this workspace's logs. Resources with their own endpoint keep sending to it. Setting it up again needs the token, on Render's dashboard."
        case .metricsStream:
            "Render stops sending this workspace's metrics. Setting it up again needs the token, on Render's dashboard."
        case .override(let override):
            switch store.destinationAfterRemovingOverride {
            case .stream:
                "\(override.displayName)'s logs will go to the workspace log stream."
            case .nowhere:
                "\(override.displayName)'s logs will follow the workspace's setting. The workspace has no log stream, so they won't be sent anywhere."
            case .unknown:
                "\(override.displayName)'s logs will follow the workspace's setting. The workspace log stream couldn't be loaded, so where they'll go isn't known. Refresh to check first."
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

private struct OverrideRow: View {
    let override: ResourceLogOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(override.displayName)
                .font(.headline)
            switch override.setting {
            case .send(let endpoint):
                Text(endpoint.isEmpty ? "Sent to its own endpoint" : "Sent to \(endpoint)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            case .drop:
                Text("Not sent")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .other(let raw):
                Text(raw.isEmpty ? "Unknown setting" : raw.capitalized)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
