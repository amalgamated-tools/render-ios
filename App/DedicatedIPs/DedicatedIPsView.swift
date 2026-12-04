import RenderAPI
import SwiftUI

/// The workspace's dedicated IP sets, pushed from the workspace screen. Read-only: creating a set
/// is billed, so it stays on the dashboard.
struct DedicatedIPsView: View {
    @State private var store: DedicatedIPsStore

    init(client: RenderClient, ownerID: String) {
        _store = State(initialValue: DedicatedIPsStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        List {
            if store.hasLoaded {
                if let message = store.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if store.sets.isEmpty, store.errorMessage == nil {
                    ContentUnavailableView(
                        "No Dedicated IPs",
                        systemImage: "network",
                        description: Text("Dedicated IP sets give a region's services fixed outbound addresses. Ones you add on Render appear here.")
                    )
                }
                ForEach(store.sets) { set in
                    NavigationLink {
                        DedicatedIPSetView(store: store, setID: set.id)
                    } label: {
                        DedicatedIPSetRow(set: set)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Dedicated IPs")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
    }
}

private struct DedicatedIPSetRow: View {
    let set: DedicatedIPSet

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(set.name)
                .font(.headline)
            Text("\(set.regionTitle) · \(set.status.title) · ^[\(set.addresses.count) address](inflect: true)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One set's addresses and environments. Reads the set from the store, so a refresh of the list
/// shows here too.
private struct DedicatedIPSetView: View {
    let store: DedicatedIPsStore
    let setID: String

    var body: some View {
        List {
            if let message = store.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            if let set = store.set(id: setID) {
                Section {
                    LabeledContent("Region", value: set.regionTitle)
                    LabeledContent("Status", value: set.status.title)
                    LabeledContent("Created") {
                        Text(set.createdAt, format: .dateTime.year().month().day())
                    }
                    if !set.description.isEmpty {
                        Text(set.description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Addresses") {
                    if set.addresses.isEmpty {
                        Text("Render hasn't assigned addresses yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(set.addresses, id: \.self) { address in
                        Text(address)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
                Section {
                    if set.environments.isEmpty {
                        Text("Every service in this workspace in \(set.regionTitle).")
                    }
                    ForEach(set.environments) { environment in
                        Text(environment.displayName)
                    }
                } header: {
                    Text("Applies To")
                }
            } else {
                ContentUnavailableView("Dedicated IP Set Not Found", systemImage: "network")
            }
        }
        .navigationTitle(store.set(id: setID)?.name ?? "Dedicated IPs")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
    }
}
