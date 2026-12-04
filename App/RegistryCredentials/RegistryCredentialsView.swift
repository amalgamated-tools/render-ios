import RenderAPI
import SwiftUI

/// The workspace's registry credentials, pushed from the workspace screen. Read-only: each row
/// already shows everything Render returns about a credential.
struct RegistryCredentialsView: View {
    @State private var store: RegistryCredentialsStore

    init(client: RenderClient, ownerID: String) {
        _store = State(initialValue: RegistryCredentialsStore(client: client, ownerID: ownerID))
    }

    var body: some View {
        List {
            if store.hasLoaded {
                if let message = store.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if store.mayHaveMore {
                    MoreOnRenderNote(
                        limit: RegistryCredentialsStore.limit, noun: "registry credentials", isCertain: false
                    )
                }
                if store.credentials.isEmpty, store.errorMessage == nil {
                    ContentUnavailableView(
                        "No Registry Credentials",
                        systemImage: "key",
                        description: Text("Credentials you add on Render for pulling private images appear here.")
                    )
                }
                ForEach(store.credentials) { credential in
                    RegistryCredentialRow(credential: credential)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Registry Credentials")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
    }
}

private struct RegistryCredentialRow: View {
    let credential: RegistryCredential

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(credential.name)
                .font(.headline)
            Text("\(credential.registry.title) · \(credential.username)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Updated \(credential.updatedAt, format: .relative(presentation: .named))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
