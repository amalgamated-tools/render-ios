import Foundation
import Observation
import RenderAPI

/// Push notifications through the relay: this phone's choice, its registrations, and turning push
/// on for a workspace.
///
/// Two switches, owned by different people:
/// - **The workspace's**, which an admin turns on once. The app creates a Render webhook pointing at
///   the relay, then asks the relay to start accepting it. The relay reads the webhook's secret
///   itself, with the admin's credential, so nobody hands it one.
/// - **This phone's**, which any member turns on. The phone registers with the relay for the
///   services it watches in each workspace, and re-registers whenever the watchlist changes.
///
/// Polling keeps running either way: Render has no webhook for high disk usage, and push is only
/// as reliable as the relay.
@MainActor
@Observable
final class PushStore {
    enum WorkspaceState: Equatable {
        case unknown
        case on
        /// No admin has turned push on yet.
        case off
        case failed(String)

        var failureMessage: String? {
            if case let .failed(message) = self { message } else { nil }
        }
    }

    /// The name the app gives the Render webhook it creates, so it's recognizable on the Webhooks
    /// screen.
    static let webhookName = "Render iOS push notifications"

    /// Which APNs server this build's tokens belong to. Debug builds run from Xcode get development
    /// (sandbox) tokens; archives for TestFlight and the App Store are Release and get production
    /// ones. The relay has to send each token to the matching server.
    #if DEBUG
    static let isSandboxBuild = true
    #else
    static let isSandboxBuild = false
    #endif

    /// Whether this build has a relay at all. Without one, the settings section is hidden.
    var isAvailable: Bool { relay != nil }
    /// This phone's choice. Kept across launches, so the token can be re-registered on each one.
    private(set) var isOn: Bool
    private(set) var workspaces: [String: WorkspaceState] = [:]
    /// The last thing that went wrong, for the settings screen.
    private(set) var errorMessage: String?
    /// True while turning push on or off for a workspace.
    private(set) var isChangingWorkspace = false

    private let relay: PushRelayClient?
    private let watchlist: WatchlistStore
    private let defaults: UserDefaults
    private let sharedDefaults: UserDefaults?
    private let sandbox: Bool
    private let registerForRemote: @MainActor () -> Void
    private let requestAuthorization: @MainActor () async -> Bool
    private let makeClient: @MainActor () -> RenderClient

    private var deviceToken: String?
    /// Workspaces the relay may still have this phone in, so it can unregister from one it no longer
    /// watches anything in, even after a relaunch. A workspace stays here until its unregister
    /// succeeds, so one that failed (the relay was unreachable) is retried on a later sync.
    private var registered: Set<String>
    private var syncTask: Task<Void, Never>?
    private var needsAnotherSync = false

    private static let isOnKey = "push.isOn"
    private static let registeredKey = "push.registeredOwners"
    private static let tokenKey = "push.deviceToken"

    init(
        relay: PushRelayClient?,
        watchlist: WatchlistStore,
        defaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = UserDefaults(suiteName: PushContent.appGroup),
        sandbox: Bool,
        registerForRemote: @escaping @MainActor () -> Void,
        requestAuthorization: @escaping @MainActor () async -> Bool,
        makeClient: @escaping @MainActor () -> RenderClient
    ) {
        self.relay = relay
        self.watchlist = watchlist
        self.defaults = defaults
        self.sharedDefaults = sharedDefaults
        self.sandbox = sandbox
        self.registerForRemote = registerForRemote
        self.requestAuthorization = requestAuthorization
        self.makeClient = makeClient
        isOn = relay != nil && defaults.bool(forKey: Self.isOnKey)
        registered = Set(defaults.stringArray(forKey: Self.registeredKey) ?? [])
        deviceToken = defaults.string(forKey: Self.tokenKey)
    }

    // MARK: - This phone

    /// Called at launch. Apple can change a phone's token, so it's asked for on every launch while
    /// push is on; the answer arrives in ``receivedDeviceToken(_:)``.
    func launched() {
        saveNames()
        if isOn {
            registerForRemote()
        } else if !registered.isEmpty {
            // An unregister that failed while turning off. It needs no credential, so retry now.
            Task { await sync() }
        }
    }

    func turnOn() async {
        guard relay != nil else { return }
        errorMessage = nil
        guard await requestAuthorization() else {
            errorMessage = "Notifications are turned off for this app. Turn them on in Settings first."
            return
        }
        isOn = true
        defaults.set(true, forKey: Self.isOnKey)
        registerForRemote()
        // A token from an earlier launch is still good until Apple says otherwise.
        if deviceToken != nil { await sync() }
    }

    /// Unregisters through ``sync()``, so it waits for a registration already in flight and then
    /// removes that too, rather than racing it.
    func turnOff() async {
        isOn = false
        defaults.set(false, forKey: Self.isOnKey)
        errorMessage = nil
        await sync()
    }

    func receivedDeviceToken(_ token: Data) async {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        if let old = deviceToken, old != hex, let relay {
            // The relay also drops the old token when Apple rejects it, so a failure here is
            // harmless. The workspaces stay in `registered`, for the new token's sync to settle.
            for ownerID in registered.sorted() {
                try? await relay.unregister(ownerID: ownerID, token: old)
            }
        }
        deviceToken = hex
        defaults.set(hex, forKey: Self.tokenKey)
        await sync()
    }

    func registrationFailed(_ error: Error) {
        errorMessage = "This phone couldn't register for push notifications: \(error.localizedDescription)"
    }

    /// Brings the relay in line with the watchlist: registers this phone, for the services it
    /// watches there, with every workspace it watches something in, and unregisters it from any it
    /// no longer does, or from every one while push is off. Calls made while one is running are
    /// folded into a single rerun, so the relay only ever sees one change at a time.
    func sync() async {
        saveNames()
        if let syncTask {
            needsAnotherSync = true
            await syncTask.value
            return
        }
        let task = Task { await self.performSyncs() }
        syncTask = task
        await task.value
    }

    private func performSyncs() async {
        repeat {
            needsAnotherSync = false
            await performSync()
        } while needsAnotherSync
        syncTask = nil
    }

    private func performSync() async {
        guard let relay else { return }
        guard let token = deviceToken else {
            // Without a token this phone was never registered anywhere.
            setRegisteredOwners([])
            return
        }
        let byOwner = isOn ? Dictionary(grouping: watchlist.watched, by: \.ownerID) : [:]
        var failure: String?
        for ownerID in Set(byOwner.keys).union(registered).sorted() {
            let serviceIDs = byOwner[ownerID]?.map(\.id).sorted() ?? []
            if serviceIDs.isEmpty {
                // Kept in `registered` if this fails, so a later sync tries again.
                if (try? await relay.unregister(ownerID: ownerID, token: token)) != nil {
                    setRegistered(ownerID, false)
                }
                continue
            }
            // Turned off while this ran. Its rerun unregisters instead.
            guard isOn else { break }
            // Recorded before asking: if the relay saves it but the answer never arrives, a later
            // turn-off or unwatch still has to remove it. Only a definite refusal undoes this.
            let wasRegistered = registered.contains(ownerID)
            setRegistered(ownerID, true)
            do {
                try await relay.register(ownerID: ownerID, token: token, sandbox: sandbox, serviceIDs: serviceIDs)
                workspaces[ownerID] = .on
            } catch PushRelayClient.Failure.workspaceOff {
                setRegistered(ownerID, false)
                workspaces[ownerID] = .off
            } catch PushRelayClient.Failure.notSignedIn {
                // Refused before anything was saved. Apple's token usually arrives at launch,
                // before the session is restored, and signing in syncs again, so this isn't worth
                // an error on the settings screen.
                setRegistered(ownerID, wasRegistered)
                continue
            } catch {
                let message = Self.message(for: error)
                workspaces[ownerID] = .failed(message)
                failure = message
            }
        }
        errorMessage = isOn ? failure : nil
    }

    /// Clears everything on sign-out: the phone unregisters (which needs no credential) and forgets
    /// its choice, so the next account starts from off.
    func reset() async {
        await turnOff()
        workspaces = [:]
        PushContent.saveNames([:], in: sharedDefaults)
    }

    // MARK: - The workspace

    func refreshStatus(ownerID: String) async {
        guard let relay else { return }
        let enabled: Bool
        do {
            enabled = try await relay.status(ownerID: ownerID).enabled
        } catch {
            workspaces[ownerID] = .failed(Self.message(for: error))
            return
        }
        workspaces[ownerID] = enabled ? .on : .off
        // The local record can't prove the relay still has this phone: another admin may have
        // turned the workspace on after this phone was refused, or off and on again, which drops
        // every registration. Registering is idempotent, so reconcile rather than trust it.
        if enabled, isOn, deviceToken != nil,
           watchlist.watched.contains(where: { $0.ownerID == ownerID }) {
            await sync()
        }
    }

    /// Turns push on for a whole workspace: makes sure a Render webhook points at the relay and
    /// sends the events it pushes, then has the relay start accepting it. Admins only; Render
    /// refuses the webhook calls for anyone else, and the relay checks again.
    @discardableResult
    func enableWorkspace(ownerID: String) async -> Bool {
        guard let relay, !isChangingWorkspace else { return false }
        isChangingWorkspace = true
        defer { isChangingWorkspace = false }
        errorMessage = nil
        do {
            let status = try await relay.status(ownerID: ownerID)
            let webhooks = WebhooksStore(client: makeClient(), ownerID: ownerID)
            await webhooks.load()
            if let message = webhooks.errorMessage { throw PushRelayClient.Failure.failed(message) }

            let wanted = Set(PushContent.webhookEventTypes)
            if let existing = webhooks.webhooks.first(where: { $0.url == status.webhookURL }) {
                // Reused rather than duplicated. An existing filter that misses an event the relay
                // pushes is widened, and a disabled one is turned back on.
                if !existing.isEnabled || !(existing.receivesAllEvents || wanted.isSubset(of: existing.eventFilter)) {
                    var draft = WebhookDraft(existing)
                    draft.isEnabled = true
                    if !existing.receivesAllEvents { draft.eventFilter.formUnion(wanted) }
                    guard await webhooks.update(existing, to: draft) else {
                        throw PushRelayClient.Failure.failed(webhooks.actionResult?.message ?? "Couldn't update the webhook.")
                    }
                }
            } else {
                let draft = WebhookDraft(name: Self.webhookName, url: status.webhookURL, isEnabled: true, eventFilter: wanted)
                guard await webhooks.create(draft) != nil else {
                    throw PushRelayClient.Failure.failed(webhooks.actionResult?.message ?? "Couldn't create the webhook.")
                }
            }

            try await relay.enable(ownerID: ownerID)
            workspaces[ownerID] = .on
        } catch {
            errorMessage = Self.message(for: error)
            return false
        }
        await sync()
        return true
    }

    /// Turns push off for everyone in the workspace: the relay forgets the workspace and every
    /// phone registered with it, then the app deletes the webhook so Render stops sending.
    @discardableResult
    func disableWorkspace(ownerID: String) async -> Bool {
        guard let relay, !isChangingWorkspace else { return false }
        isChangingWorkspace = true
        defer { isChangingWorkspace = false }
        errorMessage = nil
        do {
            let status = try await relay.status(ownerID: ownerID)
            try await relay.disable(ownerID: ownerID)
            setRegistered(ownerID, false)
            workspaces[ownerID] = .off

            let webhooks = WebhooksStore(client: makeClient(), ownerID: ownerID)
            await webhooks.load()
            for webhook in webhooks.webhooks where webhook.url == status.webhookURL {
                guard await webhooks.delete(webhook) else {
                    throw PushRelayClient.Failure.failed(
                        "Push is off, but the webhook couldn't be deleted: "
                            + (webhooks.actionResult?.message ?? "unknown error")
                    )
                }
            }
        } catch {
            errorMessage = Self.message(for: error)
            return false
        }
        return true
    }

    // MARK: - Helpers

    /// The extension fills in names from these, since the relay never sends any.
    private func saveNames() {
        let names = Dictionary(watchlist.watched.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        PushContent.saveNames(names, in: sharedDefaults)
    }

    private func setRegistered(_ ownerID: String, _ isRegistered: Bool) {
        var owners = registered
        if isRegistered { owners.insert(ownerID) } else { owners.remove(ownerID) }
        setRegisteredOwners(owners)
    }

    private func setRegisteredOwners(_ owners: Set<String>) {
        registered = owners
        defaults.set(owners.sorted(), forKey: Self.registeredKey)
    }

    private static func message(for error: Error) -> String {
        (error as? PushRelayClient.Failure)?.message ?? error.localizedDescription
    }
}
