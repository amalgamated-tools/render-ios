import Foundation

/// What the app and its Notification Service Extension agree on about a push from the relay.
///
/// Compiled into both targets. The relay sends IDs only, never names, so the extension turns a push
/// into readable text from two things: the event type (a fixed table here) and the service names
/// the app saved to the shared App Group when the user watched them.
///
/// The extension deliberately makes no network calls. Asking Render for the name would mean a
/// second process holding the OAuth credential, and Render hands out a new refresh token on every
/// refresh, so two processes refreshing at once can sign the user out (see `SharedCredentials`).
enum PushContent {
    static let appGroup = "group.com.veverkap.RenderiOS"
    /// Shared-defaults key for the `[serviceID: name]` map.
    static let namesKey = "push.serviceNames"
    /// Shared-defaults key for the event IDs of recent pushes, oldest first.
    static let pushedKey = "push.pushedEventIDs"
    /// How many pushed event IDs to keep. The background poll only looks back a few hours, so this
    /// only has to outlast a burst of failures between two polls.
    static let pushedLimit = 200

    /// The notification body for a relay push, or `nil` for an event type the relay shouldn't
    /// have sent, which then keeps the relay's generic wording.
    ///
    /// The wording matches `ServiceEventWithCursor.EventPayload._TypePayload.displayName`, so a
    /// push and the background poll describe the same failure the same way. A test holds them
    /// together.
    static func body(eventType: String, status: String?) -> String? {
        switch eventType {
        case "deploy_ended": status == "failed" ? "Deploy failed" : nil
        default: displayNames[eventType]
        }
    }

    /// The event types the relay pushes, other than `deploy_ended`, with their display names.
    static let displayNames: [String: String] = [
        "server_failed": "Server failed",
        "server_hardware_failure": "Server hardware failure",
        "image_pull_failed": "Image pull failed",
        "artifact_fetch_failed": "Artifact fetch failed",
        "commit_ignored": "Commit ignored",
        "pipeline_minutes_exhausted": "Pipeline minutes exhausted",
        "service_suspended": "Service suspended",
    ]

    /// Every event type the workspace webhook has to send for the relay to see what it pushes.
    static var webhookEventTypes: [String] { displayNames.keys.sorted() + ["deploy_ended"] }

    /// Rewrites a relay push's title and body in place. Returns whether anything changed.
    @discardableResult
    static func fill(
        title: inout String,
        body: inout String,
        userInfo: [AnyHashable: Any],
        names: [String: String]
    ) -> Bool {
        var changed = false
        if let serviceID = userInfo["serviceID"] as? String, let name = names[serviceID] {
            title = name
            changed = true
        }
        if let type = userInfo["eventType"] as? String,
           let text = Self.body(eventType: type, status: userInfo["status"] as? String) {
            body = text
            changed = true
        }
        return changed
    }

    /// The names the app last saved, read from the shared App Group.
    static func savedNames(in defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) -> [String: String] {
        defaults?.dictionary(forKey: namesKey) as? [String: String] ?? [:]
    }

    static func saveNames(_ names: [String: String], in defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        defaults?.set(names, forKey: namesKey)
    }

    /// Remembers that a push for this event reached the phone. The extension calls it for every
    /// relay push, so the history survives the user tapping or clearing the notification, which
    /// removes it from Notification Center before the background poll can see it.
    static func recordPushed(eventID: String, in defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        guard let defaults else { return }
        var ids = pushedEventIDs(in: defaults)
        ids.removeAll { $0 == eventID }
        ids.append(eventID)
        defaults.set(Array(ids.suffix(pushedLimit)), forKey: pushedKey)
    }

    /// Event IDs of recent pushes, oldest first.
    static func pushedEventIDs(in defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) -> [String] {
        defaults?.stringArray(forKey: pushedKey) ?? []
    }
}
