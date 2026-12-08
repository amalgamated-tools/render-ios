import UserNotifications

/// Fills in a relay push before it's shown: the relay sends "Render / A watched service needs
/// attention." with IDs, and this swaps in the service's name and what happened.
///
/// Reads only what the app saved to the shared App Group; see ``PushContent`` for why it never
/// calls Render. If anything is missing, the relay's generic wording is shown as it arrived.
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        original = request.content
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        if let eventID = content.userInfo["eventID"] as? String {
            PushContent.recordPushed(eventID: eventID)
        }
        var title = content.title
        var body = content.body
        PushContent.fill(
            title: &title,
            body: &body,
            userInfo: content.userInfo,
            names: PushContent.savedNames()
        )
        content.title = title
        content.body = body
        contentHandler(content)
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let original { contentHandler(original) }
    }
}
