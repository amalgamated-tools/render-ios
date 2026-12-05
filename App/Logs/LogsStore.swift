import Foundation
import Observation
import RenderAPI

/// Backs the log screen: a page-by-page history walking backwards in time, an optional live tail
/// prepending to the same list, and a client-side search over what's loaded.
///
/// **Paging is by time window, not cursor.** `GET /logs` returns `hasMore` plus the
/// `nextStartTime`/`nextEndTime` to ask for, which is a better signal than the cursor convention
/// used elsewhere — Render tells us directly when the range is exhausted rather than making us infer
/// it from a short page. Windows are inclusive at the edges, so pages overlap by a line or two; IDs
/// are de-duplicated.
///
/// The list is newest-first, which makes the live tail a prepend and the next page an append.
@MainActor
@Observable
final class LogsStore {
    /// What the live tail is doing. `off` and `failed` are distinct on purpose: one is a choice, the
    /// other is something the user should be told about.
    enum LiveStatus: Equatable {
        case off
        case connecting
        case live
        case reconnecting(attempt: Int)
        case failed(String)
    }

    private(set) var lines: [LogLine] = []
    private(set) var errorMessage: String?
    private(set) var hasMore = true
    private(set) var liveStatus: LiveStatus = .off
    /// Lines held back while the tail is paused, newest first. Kept rather than dropped so pausing
    /// to read something doesn't cost you the lines that arrive while you read it.
    private(set) var pendingLines: [LogLine] = []
    private(set) var isPaused = false

    var isLoading: Bool { loads.isLoading }

    /// Client-side, over loaded lines only — instant, and doesn't disturb the live tail. Searching
    /// the *server* is what the filter sheet's text field does.
    var searchText = ""

    /// Server-side filters. Change them with ``applyFilter(_:)``, which re-runs the query from
    /// scratch, live tail included.
    private(set) var filter = LogFilter()

    let ownerID: String
    let resourceIDs: [String]

    private let client: RenderClient
    private let pageSize: Int
    /// Hard cap on retained lines. A busy service emits thousands a minute and the oldest ones off
    /// the bottom of a phone screen aren't worth the memory.
    private let maxLines: Int
    /// The window edges for the *next* page, straight from the last response.
    private var nextStartTime: Date?
    private var nextEndTime: Date?
    private var seenIDs: Set<String> = []
    private var loads = PagedLoads()
    /// Whether ``errorMessage`` came from a refresh rather than a page load. The screen shows it at
    /// the top of the list instead of the bottom, and `retry()` repeats the refresh.
    private(set) var refreshFailed = false
    /// Lines the live tail added while the current refresh was out. The refresh's page replaces the
    /// list, so these are merged back into it.
    private var tailedDuringRefresh: [LogLine] = []
    private var liveTask: Task<Void, Never>?
    /// Incremented every time a tail starts or stops, so a task outliving its `cancel()` can tell
    /// that its state updates are no longer wanted.
    private var liveGeneration = 0

    /// - Parameters:
    ///   - resourceIDs: What to show logs for. A service ID, usually.
    ///   - pageSize: Render caps `limit` at 100.
    init(
        client: RenderClient,
        ownerID: String,
        resourceIDs: [String],
        pageSize: Int = 100,
        maxLines: Int = 2000
    ) {
        self.client = client
        self.ownerID = ownerID
        self.resourceIDs = resourceIDs
        self.pageSize = pageSize
        self.maxLines = maxLines
    }

    /// Lines after the client-side search. Matches message text or any label value, because
    /// "search for the instance ID I just saw" is a real thing to want.
    var visibleLines: [LogLine] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return lines }
        return lines.filter { line in
            line.message.lowercased().contains(needle)
                || line.labels.contains { $0.value.lowercased().contains(needle) }
        }
    }

    var isLive: Bool {
        liveStatus != .off
    }

    /// The whole visible buffer as text, for share/copy.
    var exportText: String {
        // Oldest first: a log someone pastes into a ticket should read top-to-bottom in time.
        visibleLines.reversed().map(\.copyText).joined(separator: "\n")
    }

    // MARK: - History

    /// Reloads the newest page. The lines, the paging window and the live tail all stay until the
    /// page arrives, so a refresh that fails or is cancelled leaves them as they were.
    func refresh() async {
        await refreshFirstPage()
        // A page asked for around the refresh was turned away or dropped; load it now. A cancelled
        // refresh leaves the request for the next one.
        if !Task.isCancelled, loads.takePageWantedAfterRefresh() { await loadNextPage() }
    }

    private func refreshFirstPage() async {
        // A cancelled refresh puts these back, so it leaves the list as it was.
        let earlierError = (errorMessage, refreshFailed)
        errorMessage = nil
        refreshFailed = false
        tailedDuringRefresh = []
        let generation = loads.beginRefresh()
        defer { loads.end(generation) }

        do {
            let page = try await fetchPage(startTime: nil, endTime: nil)
            guard loads.isCurrent(generation), !Task.isCancelled else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            // `pendingLines` is untouched: they're newer than anything shown and already in seenIDs.
            var seen = Set(pendingLines.map(\.id))
            var fresh = (page.logs ?? []).map(LogLine.init).filter { seen.insert($0.id).inserted }
            for line in tailedDuringRefresh where seen.insert(line.id).inserted {
                insertByTimestamp(line, into: &fresh)
            }
            lines = fresh
            seenIDs = seen
            trim()
            nextStartTime = page.nextStartTime
            nextEndTime = page.nextEndTime
            hasMore = page.hasMore
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = true
            // With nothing on screen there's nothing to page from; `retry()` refreshes instead.
            if lines.isEmpty { hasMore = false }
        }
        tailedDuringRefresh = []
    }

    /// Switches to new server-side filters. Unlike a refresh this clears the lines right away, since
    /// lines from the old filters shouldn't stay on screen as if they matched, and restarts the live
    /// tail, whose subscription carries the filters.
    func applyFilter(_ filter: LogFilter) async {
        self.filter = filter
        lines = []
        pendingLines = []
        seenIDs = []
        nextStartTime = nil
        nextEndTime = nil
        // If the load is cancelled, the empty list's footer loads the first page again.
        hasMore = true
        // The old filter's error doesn't apply, and a cancel mustn't put it back.
        errorMessage = nil
        refreshFailed = false
        if isLive { restartLiveTail() }
        await refresh()
    }

    func loadNextPage() async {
        guard hasMore, let generation = loads.beginPage() else { return }
        defer { loads.end(generation) }

        do {
            let page = try await fetchPage(startTime: nextStartTime, endTime: nextEndTime)
            // A refresh that started meanwhile has replaced the list this page would extend.
            guard loads.isCurrent(generation) else { return }

            // A window with no lines comes back as `logs: null` rather than `[]` — same thing here.
            append((page.logs ?? []).map(LogLine.init))
            // Render hands back the exact window to ask for next, so there's nothing to compute —
            // and nothing to get wrong when two lines share a timestamp.
            nextStartTime = page.nextStartTime
            nextEndTime = page.nextEndTime
            hasMore = page.hasMore
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = false
            // Stop the footer from immediately retrying in a loop; the retry button re-arms it.
            hasMore = false
        }
    }

    /// Tries again after an error: the refresh if that's what failed, otherwise the same page.
    func retry() async {
        if refreshFailed {
            await refresh()
        } else {
            errorMessage = nil
            hasMore = true
            await loadNextPage()
        }
    }

    private func fetchPage(startTime: Date?, endTime: Date?) async throws -> Components.Responses.Logs200Response.Body.JsonPayload {
        try await client.api
            .listLogs(query: filter.query(ownerID: ownerID, resourceIDs: resourceIDs)
                .listLogsQuery(startTime: startTime, endTime: endTime, limit: pageSize))
            .ok.body.json
    }

    // MARK: - Live tail

    func toggleLive() {
        isLive ? stopLiveTail() : startLiveTail()
    }

    func startLiveTail() {
        guard liveTask == nil else { return }
        liveGeneration += 1
        let generation = liveGeneration
        liveStatus = .connecting
        isPaused = false
        let query = filter.query(ownerID: ownerID, resourceIDs: resourceIDs)
        liveTask = Task { [weak self] in
            await self?.runLiveTail(query: query, generation: generation)
        }
    }

    func stopLiveTail() {
        // Bumping the generation orphans the running task's state updates: cancellation isn't
        // instant, and a tail restarted by a filter change must not have the old one's "reconnecting"
        // or "failed" land on it a moment later.
        liveGeneration += 1
        liveTask?.cancel()
        liveTask = nil
        liveStatus = .off
        // Anything held back becomes ordinary history rather than being thrown away.
        flushPending()
        isPaused = false
    }

    private func runLiveTail(query: LogQuery, generation: Int) async {
        do {
            for try await event in client.logs.subscribe(to: query) {
                guard generation == liveGeneration else { return }
                switch event {
                case .connected:
                    liveStatus = .live
                case .reconnecting(let attempt, _):
                    liveStatus = .reconnecting(attempt: attempt)
                case .entry(let entry):
                    receive(LogLine(entry))
                }
            }
            // Finishing without an error only happens on cancellation, which `stopLiveTail` has
            // already accounted for.
            guard generation == liveGeneration else { return }
            liveStatus = .off
        } catch {
            guard generation == liveGeneration else { return }
            liveStatus = .failed(RenderError.wrapping(error).errorDescription ?? "The log stream stopped.")
        }
        liveTask = nil
    }

    /// Freezes the list without dropping the socket. New lines queue up in ``pendingLines``.
    func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused { flushPending() }
    }

    private func receive(_ line: LogLine) {
        guard !seenIDs.contains(line.id) else { return }
        if isPaused {
            seenIDs.insert(line.id)
            insertByTimestamp(line, into: &pendingLines)
            // The pending queue is bounded too — a tail left paused overnight shouldn't grow without
            // limit, and the lines it would drop are ones the ring buffer would drop anyway.
            if pendingLines.count > maxLines { pendingLines.removeLast(pendingLines.count - maxLines) }
        } else {
            seenIDs.insert(line.id)
            insertByTimestamp(line, into: &lines)
            trim()
            if loads.isRefreshing { tailedDuringRefresh.append(line) }
        }
    }

    private func flushPending() {
        guard !pendingLines.isEmpty else { return }
        let pending = pendingLines
        pendingLines = []
        // Already in seenIDs from `receive`, so these skip the ID filter — but not the ordering,
        // since the buffered lines and the visible ones can interleave in time.
        for line in pending.reversed() {
            insertByTimestamp(line, into: &lines)
            if loads.isRefreshing { tailedDuringRefresh.append(line) }
        }
        trim()
    }

    /// Places a live line at its position in the newest-first list.
    ///
    /// Usually that's index 0 — but `/logs/subscribe` replays a burst of recent history on connect,
    /// and those lines can be older than ones already loaded. Blind prepending put a 3:50 build line
    /// above a 3:55 one on the very first live pass. The scan walks from the top and stops at the
    /// first line that isn't newer, so the common case costs one comparison.
    private func insertByTimestamp(_ line: LogLine, into list: inout [LogLine]) {
        let index = list.firstIndex { $0.timestamp <= line.timestamp } ?? list.count
        list.insert(line, at: index)
    }

    private func restartLiveTail() {
        stopLiveTail()
        startLiveTail()
    }

    // MARK: - Buffer

    /// History pages walk backwards in time, so a page always belongs at the end of a newest-first
    /// list — no ordering search needed, unlike the live path.
    private func append(_ newLines: [LogLine]) {
        let fresh = newLines.filter { seenIDs.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        lines.append(contentsOf: fresh)
        trim()
    }

    /// Drops the oldest lines past the cap. Their IDs stay in `seenIDs`: a line that scrolled off
    /// the end and then arrives again from the live tail is a duplicate, not new.
    private func trim() {
        guard lines.count > maxLines else { return }
        lines.removeLast(lines.count - maxLines)
    }
}
