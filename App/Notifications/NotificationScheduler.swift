import Foundation
import UserNotifications

/// Turns ``FailureAlert``s into notifications on the lock screen.
///
/// Thin on purpose: everything with a rule worth testing lives in ``FailureWatcher``, and
/// `UNUserNotificationCenter` is not something a unit test can stand in for.
@MainActor
final class NotificationScheduler {
    enum Authorization: Equatable {
        /// Never asked. The only state in which asking is allowed to show a system prompt.
        case notDetermined
        case authorized
        /// Declined, or switched off in Settings later. Asking again does nothing, so the UI has to
        /// say so and point at Settings instead.
        case denied
    }

    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func authorization() async -> Authorization {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .authorized, .provisional, .ephemeral: .authorized
        default: .denied
        }
    }

    /// Asks for permission, once. Returns whether notifications can now be posted.
    @discardableResult
    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    func post(_ alerts: [FailureAlert]) async {
        let delivered = await center.deliveredNotifications()
        // Notification Center alone misses pushes the user already tapped or cleared, so the
        // extension's record of every push it saw counts too.
        let pushed = Set(delivered.compactMap { $0.request.content.userInfo[NotificationRouter.eventIDKey] as? String })
            .union(PushContent.pushedEventIDs())
        for alert in Self.notYetShown(alerts, deliveredEventIDs: pushed) {
            let content = UNMutableNotificationContent()
            content.title = alert.serviceName
            content.body = alert.summary
            content.sound = .default
            // Groups a service's alerts together, so a service failing repeatedly reads as one
            // situation rather than filling the lock screen.
            content.threadIdentifier = alert.serviceID
            content.userInfo = [
                NotificationRouter.serviceIDKey: alert.serviceID,
                // The tap may have to switch workspace before it can navigate, so the owner has to
                // survive the round trip through the notification.
                NotificationRouter.ownerIDKey: alert.ownerID,
            ]
            // Opens on the failure itself rather than the service — the "why" is the point of tapping.
            if let eventID = alert.eventID {
                content.userInfo[NotificationRouter.eventIDKey] = eventID
            }

            // A nil trigger delivers immediately, which is what a background wake wants — the
            // failure already happened.
            let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    /// Drops alerts for events a push already reported. With push on, the relay usually reports a
    /// failure within seconds, and the background poll finds the same event later; its notification
    /// has a different identifier, so iOS wouldn't replace it, and it would show twice.
    nonisolated static func notYetShown(_ alerts: [FailureAlert], deliveredEventIDs: Set<String>) -> [FailureAlert] {
        alerts.filter { alert in alert.eventID.map { !deliveredEventIDs.contains($0) } ?? true }
    }
}
