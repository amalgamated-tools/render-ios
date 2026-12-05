import Foundation
import Observation
import RenderAPI

/// One service's one-off jobs: history, starting a new one, cancelling one that's still going.
///
/// What the live API showed, which shaped this:
/// - **A job runs on its service's image and plan, and the Free plan can't run one.** Render answers
///   `400 "free tier plans are not supported for jobs"`. `startUnavailableReason(plan:)` says so up
///   front rather than letting the user type a command only to be refused.
/// - **Starting and cancelling both answer with the job itself**, so the list is updated from the
///   reply rather than refetched.
/// - **A job finishes on its own schedule.** While any job on screen is pending or running, each of
///   those is re-read on a timer, and the timer stops as soon as none are.
@MainActor
@Observable
final class JobsStore {
    private(set) var jobs: [JobSummary] = []
    private(set) var errorMessage: String?
    private(set) var hasMore = true
    /// Set while a start or cancel is in flight: the job ID being cancelled, or `startKey` for a start.
    private(set) var writeInFlight: String?
    private(set) var actionResult: ConfigActionResult?

    var isLoading: Bool { loads.isLoading }

    static let startKey = "start"

    private let client: RenderClient
    let serviceID: String
    private let pageSize: Int
    private let pollInterval: Duration
    private var nextCursor: String?
    private var pollTask: Task<Void, Never>?
    private var loads = PagedLoads()
    /// Whether ``errorMessage`` came from a refresh rather than a page load. The screen shows it at
    /// the top of the list instead of the bottom, and `retry()` repeats the refresh.
    private(set) var refreshFailed = false
    /// Jobs started since the current refresh was sent. Its page can miss them, so they're kept, in
    /// the state the store has for them when the page lands: a cancel or a poll may have moved them.
    private var startedDuringRefresh: [String] = []

    init(client: RenderClient, serviceID: String, pageSize: Int = 20, pollInterval: Duration = .seconds(4)) {
        self.client = client
        self.serviceID = serviceID
        self.pageSize = pageSize
        self.pollInterval = pollInterval
    }

    /// Why this service can't start a job, or `nil` when it can. Only the Free plan is known to be
    /// refused; anything else is left to Render to answer.
    static func startUnavailableReason(plan: Components.Schemas.Plan?) -> String? {
        plan == .free ? "Jobs need a paid instance type. This service is on Free." : nil
    }

    // MARK: - Reading

    /// Reloads the first page. The jobs on screen stay until it arrives, so a refresh that fails or
    /// is cancelled leaves them, and paging carries on from where it was.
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
        startedDuringRefresh = []
        let generation = loads.beginRefresh()
        defer { loads.end(generation) }

        do {
            let page = try await makePaginator().firstPage()
            guard loads.isCurrent(generation), !Task.isCancelled else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            let current = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Polling or a cancel may have moved a job past the page's copy; a job only moves forward.
            let fetched = page.elements.map { job in
                guard let held = current[job.id],
                      let old = held.status?.progress, let new = job.status?.progress, new < old
                else { return job }
                return held
            }
            let fetchedIDs = Set(fetched.map(\.id))
            // A job started while the page was loading may be too new to be on it.
            // Recorded oldest first, but the list shows the newest job at the top.
            jobs = startedDuringRefresh.reversed().filter { !fetchedIDs.contains($0) }.compactMap { current[$0] } + fetched
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else {
                if loads.isCurrent(generation) { (errorMessage, refreshFailed) = earlierError }
                return
            }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = true
            // With nothing on screen there's nothing to page from; `retry()` refreshes instead.
            if jobs.isEmpty { hasMore = false }
        }
        startPollingIfNeeded()
    }

    func loadNextPage() async {
        guard hasMore, let generation = loads.beginPage() else { return }
        defer { loads.end(generation) }

        do {
            let page = try await makePaginator().firstPage(after: nextCursor)
            // A refresh that started meanwhile has replaced the list this page would extend.
            guard loads.isCurrent(generation) else { return }
            // A job started while the page was loading is already at the top; don't list it twice.
            let known = Set(jobs.map(\.id))
            jobs.append(contentsOf: page.elements.filter { !known.contains($0.id) })
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            guard !Task.isCancelled, loads.isCurrent(generation) else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
            refreshFailed = false
            hasMore = false
        }
        // A later page can hold an older job that's still running.
        startPollingIfNeeded()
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

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func dismissActionResult() {
        actionResult = nil
    }

    // MARK: - Writing

    /// Starts a job running `command` on this service. Returns whether Render accepted it.
    @discardableResult
    func start(command: String) async -> Bool {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, writeInFlight == nil else { return false }

        writeInFlight = Self.startKey
        actionResult = nil
        defer { writeInFlight = nil }

        do {
            let job = try await client.api.postJob(
                path: .init(serviceId: serviceID),
                body: .json(.init(startCommand: command))
            ).created.body.json
            let summary = JobSummary(job)
            jobs.removeAll { $0.id == summary.id }
            jobs.insert(summary, at: 0)
            if loads.isRefreshing { startedDuringRefresh.append(summary.id) }
            actionResult = .success("Job started.")
            startPollingIfNeeded()
            return true
        } catch {
            actionResult = .failure(error)
            return false
        }
    }

    func cancel(jobID: String) async {
        guard writeInFlight == nil else { return }
        writeInFlight = jobID
        actionResult = nil
        defer { writeInFlight = nil }

        do {
            let job = try await client.api.cancelJob(
                path: .init(serviceId: serviceID, jobId: jobID)
            ).ok.body.json
            replace(JobSummary(job))
            actionResult = .success("Job canceled.")
        } catch {
            actionResult = .failure(error)
            // The job may have finished between the tap and the request; show where it actually is.
            await fetch(jobID: jobID)
        }
        startPollingIfNeeded()
    }

    /// Re-reads one job. Used by the detail screen, which opens on the list's copy, so it also starts
    /// polling if that job turns out to be still going.
    func reread(jobID: String) async {
        await fetch(jobID: jobID)
        startPollingIfNeeded()
    }

    func job(id: String) -> JobSummary? {
        jobs.first { $0.id == id }
    }

    // MARK: - Internals

    /// Polling and the detail refresh both read here. A missed read leaves the last known state on
    /// screen, and the next tick tries again.
    private func fetch(jobID: String) async {
        guard let job = try? await client.api.retrieveJob(
            path: .init(serviceId: serviceID, jobId: jobID)
        ).ok.body.json else { return }
        replace(JobSummary(job))
    }

    private func replace(_ job: JobSummary) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            // A job only moves forward. Reads overlap (polling, the detail screen, a cancel's reply),
            // so a reply that was sent earlier can land later; don't let it move a job back.
            if let new = job.status?.progress, let old = jobs[index].status?.progress, new < old { return }
            jobs[index] = job
        } else {
            jobs.insert(job, at: 0)
        }
    }

    private func startPollingIfNeeded() {
        guard jobs.contains(where: \.isActive) else {
            stopPolling()
            return
        }
        guard pollTask == nil else { return }

        let interval = pollInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                for id in self.jobs.filter(\.isActive).map(\.id) {
                    await self.fetch(jobID: id)
                }
                if !self.jobs.contains(where: \.isActive) {
                    self.pollTask = nil
                    return
                }
            }
        }
    }

    private func makePaginator() -> CursorPaginator<Components.Schemas.JobWithCursor, JobSummary> {
        let client = client
        let serviceID = serviceID
        return CursorPaginator(pageSize: pageSize) { cursor, limit in
            try await client.api
                .listJob(path: .init(serviceId: serviceID), query: .init(cursor: cursor, limit: limit))
                .ok.body.json
        } unwrap: { envelope in
            (JobSummary(envelope.job), envelope.cursor)
        }
    }
}

extension Components.Schemas.ServiceType {
    /// One-off jobs run a command on the service's own image, so they need a service that has one.
    /// A static site is files on a CDN.
    var supportsJobs: Bool { self != .staticSite }
}
