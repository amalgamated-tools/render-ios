import UIKit

/// The only parts of `UIApplicationDelegate` SwiftUI has no equivalent for: Apple hands the push
/// device token to these callbacks and nowhere else.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        FailureWatchCoordinator.shared.push.launched()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await FailureWatchCoordinator.shared.push.receivedDeviceToken(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        FailureWatchCoordinator.shared.push.registrationFailed(error)
    }
}
