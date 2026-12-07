import Foundation
import Observation
import OpenAPIRuntime
import RenderAPI

/// One flow run: its input, result, error, attempts and steps, cancelling it, and sending it signals.
/// An unfinished run is refreshed every few seconds while the screen is open, so its steps appear as
/// they happen.
@MainActor
@Observable
final class FlowRunDetailStore {
    private(set) var run: FlowRunDetail?
    /// In the order the flow started them, which is the order Render lists them in. Repeated steps
    /// share a seq, and their keys say nothing about order, so the list isn't re-sorted.
    private(set) var steps: [FlowRunStep] = []
    /// True when the run has more steps than one page holds; the screen says only the first are shown.
    private(set) var hasMoreSteps = false
    /// The run's flow by name. Nil until looked up, or if the lookup failed; the screen shows the ID.
    private(set) var flowName: String?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var isCanceling = false
    private(set) var actionResult: TaskRunActionResult?
    private(set) var isSignaling = false
    /// Why the last signal wasn't sent: bad input, or Render's answer. Shown in the signal sheet.
    private(set) var signalError: String?

    let runID: String
    private let client: RenderClient
    private let refreshInterval: Duration

    init(client: RenderClient, runID: String, flowName: String? = nil, refreshInterval: Duration = .seconds(3)) {
        self.client = client
        self.runID = runID
        self.flowName = flowName
        self.refreshInterval = refreshInterval
    }

    var canCancel: Bool { run.map { !$0.status.isFinished } ?? false }
    /// Only an unfinished run takes signals; Render answers 409 for a finished one.
    var canSignal: Bool { canCancel }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        // The run and its steps load side by side, but the steps are best-effort: if only they
        // fail, the run still shows (and keeps refreshing), with the steps from the last load.
        let id = runID
        async let detail = client.api.getFlowRun(path: .init(flowRunId: id)).ok.body.json
        async let stepPage = try? client.api.listFlowRunSteps(path: .init(flowRunId: id), query: .init(limit: 100)).ok.body.json
        let loaded: Operations.GetFlowRun.Output.Ok.Body.JsonPayload
        do {
            loaded = try await detail
        } catch {
            _ = await stepPage
            guard !Task.isCancelled else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
            return
        }
        run = FlowRunDetail(loaded)
        errorMessage = nil
        if let page = await stepPage {
            steps = page.steps.map(FlowRunStep.init)
            hasMoreSteps = page.hasMore
        }
        if flowName == nil {
            flowName = try? await client.api.getFlow(path: .init(flowId: loaded.flowId)).ok.body.json.name
        }
    }

    /// Loads, then keeps refreshing until the run finishes or the screen goes away. A run that never
    /// loaded isn't polled: pull to refresh retries it.
    func watch() async {
        await load()
        while !Task.isCancelled, run.map({ !$0.status.isFinished }) ?? false {
            try? await Task.sleep(for: refreshInterval)
            if Task.isCancelled { break }
            await load()
        }
    }

    /// Cancels the run. Steps it already took stay done.
    func cancel() async {
        guard canCancel, !isCanceling else { return }
        isCanceling = true
        defer { isCanceling = false }
        do {
            _ = try await client.api.cancelFlowRun(path: .init(flowRunId: runID)).noContent
            actionResult = TaskRunActionResult(message: "Run canceled.", isFailure: false)
            await load()
        } catch {
            actionResult = TaskRunActionResult(
                message: "Couldn't cancel: \(RenderError.wrapping(error).errorDescription ?? "unknown error")",
                isFailure: true
            )
        }
    }

    /// Sends a signal on `channel`, with the typed JSON as its payload (blank sends none). Returns
    /// true once Render has it; otherwise `signalError` says why.
    ///
    /// Signals have no idempotency key, so a send whose answer was lost may have arrived anyway.
    /// Trying again then delivers it twice, which is why nothing retries a send automatically.
    func sendSignal(channel: String, payloadText: String) async -> Bool {
        guard !isSignaling else { return false }
        let payload: OpenAPIValueContainer?
        do {
            try Self.validateChannel(channel)
            payload = try Self.parsePayload(payloadText)
        } catch {
            signalError = error.errorDescription
            return false
        }

        isSignaling = true
        defer { isSignaling = false }
        do {
            _ = try await client.api.deliverFlowRunSignal(
                path: .init(flowRunId: runID, channelName: channel),
                body: .json(.init(payload: payload))
            ).created
            signalError = nil
            actionResult = TaskRunActionResult(message: "Signal sent on \u{201C}\(channel)\u{201D}.", isFailure: false)
            await load()
            return true
        } catch {
            signalError = RenderError.wrapping(error).errorDescription
            return false
        }
    }

    func clearSignalError() { signalError = nil }

    func dismissActionResult() { actionResult = nil }

    enum SignalInputError: Error, LocalizedError, Equatable {
        case emptyChannel, channelTooLong, badChannelCharacters, notJSON

        var errorDescription: String? {
            switch self {
            case .emptyChannel: "Enter a channel name."
            case .channelTooLong: "A channel name can be at most 128 characters."
            case .badChannelCharacters: "A channel name can use only letters, digits, spaces, periods, underscores and hyphens."
            case .notJSON: "The payload isn't valid JSON."
            }
        }
    }

    /// Render's rule for channel names: 1 to 128 of `A-Z a-z 0-9 space . _ -`. Checked here so a
    /// typo is caught before anything is sent. Spaces are allowed and sent percent-encoded.
    nonisolated static func validateChannel(_ channel: String) throws(SignalInputError) {
        if channel.isEmpty { throw .emptyChannel }
        if channel.count > 128 { throw .channelTooLong }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._-")
        if !channel.allSatisfy(allowed.contains) { throw .badChannelCharacters }
    }

    /// Any JSON value, including a bare string or number. Blank means no payload.
    nonisolated static func parsePayload(_ text: String) throws(SignalInputError) -> OpenAPIValueContainer? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil,
              let value = try? JSONDecoder().decode(OpenAPIValueContainer.self, from: data) else {
            throw .notJSON
        }
        return value
    }
}

/// One step's input, result and error, fetched when the step is opened.
@MainActor
@Observable
final class FlowRunStepStore {
    private(set) var detail: FlowRunStepDetail?
    private(set) var errorMessage: String?

    let runID: String
    /// The step as last loaded: first from the run's step list, then from its own endpoint, so its
    /// status and finish time are as current as its result.
    private(set) var step: FlowRunStep
    private let client: RenderClient

    init(client: RenderClient, runID: String, step: FlowRunStep) {
        self.client = client
        self.runID = runID
        self.step = step
    }

    func load() async {
        do {
            let loaded = try await client.api.getFlowRunStep(
                path: .init(flowRunId: runID, stepSeq: step.seq),
                // Only a step repeated under one seq has a key. Render accepts "" too, but leaving it
                // out says the same thing more plainly.
                query: .init(stepKey: step.stepKey.isEmpty ? nil : step.stepKey)
            ).ok.body.json
            step = FlowRunStep(loaded)
            var loadedDetail = FlowRunStepDetail(loaded)
            if !loadedDetail.listsFailedAttempts {
                loadedDetail.failedAttempts = await probedFailedAttempts()
            }
            detail = loadedDetail
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
        }
    }

    /// Most tries asked about one by one, for when the step's own endpoint leaves out its list.
    static let maxProbedAttempts: Int64 = 20

    /// Asks for tries 0, 1, 2… until Render has none, which is how a step that never failed is
    /// told apart: its try 0 is a 404. Render keeps only failed tries, so the successful one ends
    /// the list too. Any other error ends it as well, since this list is extra and the step's own
    /// details have already loaded.
    private func probedFailedAttempts() async -> [FlowRunStepAttempt] {
        var found: [FlowRunStepAttempt] = []
        for number in 0..<Self.maxProbedAttempts {
            guard !Task.isCancelled,
                  let record = try? await client.api.getFlowRunStepAttempt(
                      path: .init(flowRunId: runID, stepSeq: step.seq, attempt: number),
                      query: .init(stepKey: step.stepKey.isEmpty ? nil : step.stepKey)
                  ).ok.body.json.value1 else { break }
            found.append(FlowRunStepAttempt(
                attempt: record.attempt, flowAttempt: record.flowAttempt,
                startedAt: record.startedAt, completedAt: record.completedAt, retryAt: record.retryAt
            ))
        }
        return FlowRunStepAttempt.sorted(found)
    }
}

/// One failed try of a step, with the error it failed with, fetched when the try is opened.
@MainActor
@Observable
final class FlowRunStepAttemptStore {
    private(set) var error: String?
    private(set) var hasLoaded = false
    /// The endpoint picks a try by its number alone, so after the flow itself was retried it can
    /// answer with the same-numbered try from another flow attempt. The screen says so if it does.
    private(set) var isFromOtherFlowAttempt = false
    private(set) var errorMessage: String?

    let runID: String
    let step: FlowRunStep
    let attempt: FlowRunStepAttempt
    private let client: RenderClient

    init(client: RenderClient, runID: String, step: FlowRunStep, attempt: FlowRunStepAttempt) {
        self.client = client
        self.runID = runID
        self.step = step
        self.attempt = attempt
    }

    func load() async {
        do {
            let loaded = try await client.api.getFlowRunStepAttempt(
                path: .init(flowRunId: runID, stepSeq: step.seq, attempt: attempt.attempt),
                query: .init(stepKey: step.stepKey.isEmpty ? nil : step.stepKey)
            ).ok.body.json
            error = loaded.value2.error.isEmpty ? nil : loaded.value2.error
            isFromOtherFlowAttempt = loaded.value1.flowAttempt != attempt.flowAttempt
            hasLoaded = true
            errorMessage = nil
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = RenderError.wrapping(error).errorDescription
        }
    }
}
