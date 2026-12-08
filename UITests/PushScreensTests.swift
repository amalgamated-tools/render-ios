import XCTest

/// Instant Alerts end to end, against the live relay. Writes: it watches a service, registers this
/// simulator with the relay, and turns push on for the workspace if it's off. Opt in with
/// `UI_ALLOW_WRITES=1` and name the service to watch with `UI_PUSH_SERVICE`.
///
/// With `UI_PUSH_WAIT=<seconds>`, it then waits on the home screen for a push about that service.
/// Something else has to make the service fail meanwhile, for example a deploy that exits at once.
@MainActor
final class PushScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testInstantAlerts() throws {
        guard AppDriver.value("UI_ALLOW_WRITES") == "1", let service = AppDriver.value("UI_PUSH_SERVICE") else {
            throw XCTSkip("Set UI_ALLOW_WRITES=1 and UI_PUSH_SERVICE to run this.")
        }
        let driver = AppDriver(self)
        let app = driver.app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        driver.launch()
        try driver.signIn()

        // Watch the service with the row's swipe action, unless it's already watched.
        driver.openTab("Services")
        let row = app.cells.containing(.staticText, identifier: service).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: AppDriver.timeout), "No row named \(service)")
        row.swipeLeft()
        let watch = app.buttons["Watch"].firstMatch
        if watch.waitForExistence(timeout: 3) {
            watch.tap()
        } else {
            row.swipeRight()
        }

        // Notification settings, from the account menu.
        let account = app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: AppDriver.timeout), "No account menu")
        account.tap()
        app.buttons["Notifications"].firstMatch.tap()

        let toggle = app.switches["push-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: AppDriver.timeout), "No Instant Alerts switch")
        if (toggle.value as? String) != "1" {
            toggle.switches.firstMatch.tap()
            // iOS asks for notification permission the first time.
            let allow = springboard.alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 10) { allow.tap() }
        }
        XCTAssertTrue(
            XCTWaiter.wait(
                for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)],
                timeout: AppDriver.timeout
            ) == .completed,
            "Instant Alerts didn't stay on"
        )

        // Turn the workspace on if nobody has, then wait until it says so.
        let enable = app.buttons["push-enable-workspace"]
        let on = app.descendants(matching: .any)["push-workspace-on"]
        let deadline = Date().addingTimeInterval(AppDriver.timeout)
        while Date() < deadline, !on.exists, !enable.exists { _ = on.waitForExistence(timeout: 0.5) }
        if enable.exists { enable.tap() }
        let turnedOn = on.waitForExistence(timeout: AppDriver.timeout)
        driver.screenshot("push-settings-on")
        XCTAssertTrue(turnedOn, "The workspace didn't turn on")
        let error = app.descendants(matching: .any)["push-error"]
        XCTAssertFalse(error.exists, "Push showed an error: \(error.exists ? error.label : "")")

        guard let wait = AppDriver.value("UI_PUSH_WAIT").flatMap(TimeInterval.init) else { return }
        // Banners show only outside the app, so wait on the home screen.
        XCUIDevice.shared.press(.home)
        let banner = springboard.otherElements.containing(
            NSPredicate(format: "label CONTAINS %@", service)
        ).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: wait), "No push about \(service) arrived")
        driver.screenshot("push-banner")
    }
}
