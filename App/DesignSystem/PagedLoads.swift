/// Which of a paged list's loads is current.
///
/// A refresh keeps the rows on screen until its first page arrives, so it can't wait behind a page
/// that's already loading, and that older page mustn't be appended once the refresh has replaced
/// the list. Each refresh starts a new generation; a load whose generation is no longer current
/// drops its result.
struct PagedLoads {
    private(set) var generation = 0
    /// The generation whose request is out, if any.
    private var loadingGeneration: Int?
    /// Whether the load that's out is a refresh rather than a page.
    private(set) var isRefreshing = false
    /// Set when a page was asked for while a refresh was loading, or was still loading when a refresh
    /// replaced it. The refresh keeps the rows, so the paging footer that asked stays on screen and
    /// won't ask again; the refresh loads the page instead. It stays set through a cancelled refresh,
    /// so the next one still loads it, and clears once a page load starts.
    private var pageWantedAfterRefresh = false

    var isLoading: Bool { loadingGeneration != nil }

    /// Starts a refresh, which goes ahead even while an older page is loading.
    mutating func beginRefresh() -> Int {
        // The page being replaced was asked for, and its answer will be dropped.
        if loadingGeneration != nil && !isRefreshing { pageWantedAfterRefresh = true }
        generation += 1
        loadingGeneration = generation
        isRefreshing = true
        return generation
    }

    /// Starts loading the next page, or returns `nil` when something is already loading.
    mutating func beginPage() -> Int? {
        guard loadingGeneration == nil else {
            if isRefreshing { pageWantedAfterRefresh = true }
            return nil
        }
        loadingGeneration = generation
        isRefreshing = false
        pageWantedAfterRefresh = false
        return generation
    }

    /// Ends a load. An older load ending late doesn't clear the flag for a newer one.
    mutating func end(_ generation: Int) {
        guard loadingGeneration == generation else { return }
        loadingGeneration = nil
        isRefreshing = false
    }

    /// Whether a page was asked for during a refresh, clearing the request.
    mutating func takePageWantedAfterRefresh() -> Bool {
        defer { pageWantedAfterRefresh = false }
        return pageWantedAfterRefresh
    }

    func isCurrent(_ generation: Int) -> Bool { generation == self.generation }
}
