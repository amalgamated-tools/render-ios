import XCTest

/// Edits and deletes a real Key Value instance through its screen's Actions menu.
///
/// Both change real data, so they need `UI_ALLOW_WRITES=1`, and each acts only on an instance named
/// explicitly, never the first in the list:
///
/// - `testEditKeyValue` needs `UI_EDIT_KEYVALUE` naming a throwaway instance on a paid plan. It
///   renames it to `UI_EDIT_NEW_NAME`. With `UI_EDIT_PLAN` (the menu's display name, such as
///   `Standard`) it also changes the plan, which asks for confirmation first, and with
///   `UI_EDIT_POLICY` (the API value, such as `noeviction`) it changes the eviction policy.
/// - `testDeleteKeyValue` needs `UI_DELETE_KEYVALUE` naming a throwaway instance. It deletes it
///   through the type-the-name sheet and checks the screen closes and the row is gone.
///
/// They're separate so the edit can be checked against the API before the instance is deleted.
@MainActor
final class KeyValueEditScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testEditKeyValue() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Edits a real instance; set UI_ALLOW_WRITES=1")
        guard let instance = AppDriver.value("UI_EDIT_KEYVALUE"), let newName = AppDriver.value("UI_EDIT_NEW_NAME") else {
            throw XCTSkip("Set UI_EDIT_KEYVALUE and UI_EDIT_NEW_NAME for a throwaway instance")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Key Value")
        driver.openRow(named: instance)
        openActionsItem("editKeyValueButton", in: app)

        let save = app.buttons["editKeyValueSave"]
        XCTAssertTrue(save.waitForExistence(timeout: AppDriver.timeout), "No Edit sheet")
        XCTAssertFalse(save.isEnabled, "Save is enabled before anything changed")
        driver.screenshot("keyvalue-edit-sheet")

        replaceText(in: app.textFields["editKeyValueName"], with: newName)

        let targetPlan = AppDriver.value("UI_EDIT_PLAN")
        if let targetPlan {
            pick(targetPlan, from: "Plan", in: app)
            XCTAssertFalse(app.buttons["Free"].exists, "Free is offered to a paid instance")
        }
        if let policy = AppDriver.value("UI_EDIT_POLICY") {
            pick(policy, from: "Eviction Policy", in: app)
        }
        XCTAssertTrue(save.isEnabled, "Save is still disabled after the edits")
        driver.screenshot("keyvalue-edit-filled")
        save.tap()

        if targetPlan != nil {
            let confirm = app.buttons["Save Changes"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "The cost change wasn't confirmed first")
            driver.screenshot("keyvalue-cost-confirmation")
            confirm.tap()
        }

        // The sheet closes only when Render accepts the save; a failure keeps it open with the message.
        // Watch the sheet's title, not Save: a spinner replaces Save as soon as the save starts.
        let gone = NSPredicate(format: "exists == false")
        let sheet = app.navigationBars["Edit Instance"]
        let closed = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: sheet)], timeout: 30)
        if closed != .completed {
            driver.screenshot("keyvalue-edit-failed")
            XCTFail("The Edit sheet didn't close: \(app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))")
        }
        XCTAssertTrue(app.navigationBars[newName].waitForExistence(timeout: AppDriver.timeout), "The screen doesn't show the new name")
        driver.screenshot("keyvalue-edited")

        // Render starts the restart only after answering the save, so the screen has to keep
        // checking to notice it. Opt-in, since not every edit restarts the instance.
        if AppDriver.value("UI_EXPECT_RESTART") == "1" {
            let watching = app.staticTexts["Watching for updates…"]
            XCTAssertTrue(watching.waitForExistence(timeout: 40), "The screen never noticed the restart")
            driver.screenshot("keyvalue-restarting")
            let settled = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: watching)], timeout: 600)
            XCTAssertEqual(settled, .completed, "The screen still shows the restart after 10 minutes")
            // Render can report `unavailable` briefly as a restart ends; the screen keeps checking for
            // up to 20 polls (about 2 minutes) to wait it out, so allow that plus time for the requests.
            let available = app.descendants(matching: .any)["Status: Available"].firstMatch
            XCTAssertTrue(available.waitForExistence(timeout: 150), "The screen didn't end on Available")
            driver.screenshot("keyvalue-restarted")
        }
    }

    func testDeleteKeyValue() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Deletes a real instance; set UI_ALLOW_WRITES=1")
        guard let instance = AppDriver.value("UI_DELETE_KEYVALUE") else {
            throw XCTSkip("Set UI_DELETE_KEYVALUE to a throwaway instance")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Key Value")
        let row = app.cells.containing(.staticText, identifier: instance).firstMatch
        driver.openRow(named: instance)
        openActionsItem("deleteKeyValueButton", in: app)

        let confirm = app.buttons["deleteConfirmButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "No confirmation sheet")
        XCTAssertFalse(confirm.isEnabled, "Delete is enabled before the name is typed")
        let typed = app.textFields["deleteConfirmName"]
        typed.tap()
        typed.typeText(instance)
        XCTAssertTrue(confirm.isEnabled, "Delete is still disabled after typing \(instance)")
        driver.screenshot("keyvalue-delete-sheet")
        confirm.tap()

        // The screen closes back to the list, which no longer shows the instance.
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: app.navigationBars[instance])], timeout: 30),
                       .completed, "The deleted instance's screen is still open")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: row)], timeout: 30), .completed,
                       "\(instance) is still in the list")
        driver.screenshot("keyvalue-deleted")
    }

    /// Opens the picker labelled `picker` and taps `choice` in its menu.
    private func pick(_ choice: String, from picker: String, in app: XCUIApplication) {
        let button = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", picker)).firstMatch
        for _ in 0..<3 where !button.isHittable { app.swipeUp() }
        XCTAssertTrue(button.waitForExistence(timeout: AppDriver.timeout), "No \(picker) picker")
        button.tap()
        let item = app.buttons[choice].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: AppDriver.timeout), "\(choice) isn't offered for \(picker)")
        item.tap()
    }

    private func openActionsItem(_ identifier: String, in app: XCUIApplication) {
        let actions = app.buttons["Actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: AppDriver.timeout), "No Actions menu")
        // The menu is disabled until the instance loads.
        let enabled = NSPredicate(format: "isEnabled == true")
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: actions)], timeout: AppDriver.timeout)
        actions.tap()
        let item = app.buttons[identifier].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: AppDriver.timeout), "No \(identifier) in the Actions menu")
        item.tap()
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: AppDriver.timeout), "No field \(field)")
        field.tap()
        // A tap can land mid-text; tap the trailing edge so the deletes start from the end.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let current = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2) + text)
    }
}
