import RenderAPI
import SwiftUI

/// The service list for the active owner: searchable, filterable by type, pull-to-refresh, and
/// incremental paging as you scroll. Tapping a row pushes the service detail screen.
struct ServicesListView: View {
    @State private var store: ServicesStore
    @Environment(DeletedResources.self) private var deletedResources
    /// Non-nil when the last watch attempt had something to say. The detail screen says the same
    /// things in a section footer; from a swipe there's no footer to put it in.
    @State private var watchOutcome: FailureWatchCoordinator.WatchOutcome?
    @Environment(FailureWatchCoordinator.self) private var coordinator
    @Environment(\.openURL) private var openURL

    private let client: RenderClient
    /// Passed down to the detail screen: logs are addressed by workspace, not by service, so the
    /// owner has to travel with the service ID.
    private let ownerID: String

    init(client: RenderClient, ownerID: String, environmentIDs: [String]? = nil) {
        self.client = client
        self.ownerID = ownerID
        _store = State(initialValue: ServicesStore(client: client, ownerID: ownerID, environmentIDs: environmentIDs))
    }

    /// The store's rows, less any service deleted from its screen since they loaded.
    private var visibleServices: [ServiceSummary] {
        store.visibleServices.filter { !deletedResources.contains($0.id) }
    }

    var body: some View {
        List {
            if let message = store.errorMessage, store.refreshFailed, !store.services.isEmpty {
                ListErrorRow(message: message) { await store.retry() }
            }
            ForEach(visibleServices) { service in
                row(for: service)
            }
            if store.hasMore && (store.errorMessage == nil || store.refreshFailed) {
                loadingFooter
            }
            if let message = store.errorMessage, !store.refreshFailed, !store.services.isEmpty {
                ListErrorRow(message: message) { await store.retry() }
            }
        }
        .listStyle(.plain)
        .searchable(text: $store.searchText, prompt: "Search services")
        .toolbar { typeFilterMenu }
        .overlay { emptyState }
        .refreshable { await store.refresh() }
        .task { if store.services.isEmpty { await store.refresh() } }
        .alert(
            watchOutcome?.title ?? "",
            isPresented: .init(get: { watchOutcome != nil }, set: { if !$0 { watchOutcome = nil } }),
            presenting: watchOutcome
        ) { outcome in
            if outcome == .notificationsDenied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: { outcome in
            if let message = outcome.message { Text(message) }
        }
    }

    /// The destination is a value rather than a view, so a tapped notification can push the same
    /// screen — see ``ServiceRoute``. `WorkspaceScreen` owns the matching `navigationDestination`,
    /// because it owns the stack.
    private func row(for service: ServiceSummary) -> some View {
        NavigationLink(value: ServiceRoute(id: service.id, name: service.name)) {
            ServiceRow(service: service, isWatched: coordinator.watchlist.isWatching(service.id))
        }
        .swipeActions(edge: .trailing) {
            let isWatched = coordinator.watchlist.isWatching(service.id)
            Button {
                Task { await toggleWatch(service, isWatched: isWatched) }
            } label: {
                Label(
                    isWatched ? "Stop Watching" : "Watch",
                    systemImage: isWatched ? "bell.slash" : "bell"
                )
            }
            .tint(isWatched ? .secondary : .accentColor)
        }
    }

    private func toggleWatch(_ service: ServiceSummary, isWatched: Bool) async {
        guard !isWatched else {
            coordinator.unwatch(serviceID: service.id)
            return
        }
        let outcome = await coordinator.watch(serviceID: service.id, ownerID: ownerID, name: service.name)
        // `.watching` has nothing to say — the bell appearing on the row is the confirmation.
        watchOutcome = outcome == .watching ? nil : outcome
    }

    private var loadingFooter: some View {
        HStack {
            Spacer()
            ProgressView()
            Spacer()
        }
        .listRowSeparator(.hidden)
        // onAppear (not .task) so it re-fires each time the footer scrolls back into view as pages
        // append. loadNextPage() is a no-op while a load is in flight or the list is exhausted.
        .onAppear { Task { await store.loadNextPage() } }
    }

    @ToolbarContentBuilder
    private var typeFilterMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Type", selection: $store.typeFilter) {
                    Text("All Types").tag(Components.Schemas.ServiceType?.none)
                    ForEach(Components.Schemas.ServiceType.allCases, id: \.self) { type in
                        Label(type.displayName, systemImage: type.systemImage)
                            .tag(Components.Schemas.ServiceType?.some(type))
                    }
                }
            } label: {
                Label("Filter", systemImage: store.typeFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let message = store.errorMessage, store.services.isEmpty {
            ErrorStateView(subject: "services", message: message) { await store.refresh() }
        } else if store.services.isEmpty && store.isLoading {
            SkeletonList()
        } else if store.services.allSatisfy({ deletedResources.contains($0.id) }) {
            // Every loaded service has since been deleted from its screen (or none loaded). While
            // another page is still to come, show nothing, so the footer that loads it stays visible.
            // A failed page load also clears hasMore; its retry row must stay visible.
            if !store.hasMore && store.errorMessage == nil {
                ContentUnavailableView(
                "No Services",
                systemImage: "server.rack",
                description: Text(store.isProjectScoped ? "This project has no services yet." : "This workspace has no services yet.")
            )
            }
        } else if visibleServices.isEmpty {
            // Loaded services exist, but none match the current search/filter.
            ContentUnavailableView.search
        }
    }
}
