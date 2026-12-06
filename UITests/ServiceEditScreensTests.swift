import XCTest

/// Edits and deletes a real service through the service screen's Actions menu.
///
/// Both change real data, so they need `UI_ALLOW_WRITES=1`, and each acts only on a service named
/// explicitly, never the first in the list:
///
/// - `testEditService` needs `UI_EDIT_SERVICE` naming a throwaway Node web service built from a repo
///   with auto-deploy on. It renames it to `UI_EDIT_NEW_NAME`, turns auto-deploy off and changes the
///   start command. With `UI_EDIT_PLAN` (a paid service only) it also moves it to that plan,
///   confirming first; without it, it checks the free plan's note shows instead of a picker.
/// - `testDeleteService` needs `UI_DELETE_SERVICE` naming a throwaway service. It deletes it through
///   the type-the-name sheet and checks the screen closes and the row is gone.
///
/// They're separate so the edit can be checked against the API before the service is deleted.
@MainActor
final class ServiceEditScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testEditService() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Edits a real service; set UI_ALLOW_WRITES=1")
        guard let service = AppDriver.value("UI_EDIT_SERVICE"), let newName = AppDriver.value("UI_EDIT_NEW_NAME") else {
            throw XCTSkip("Set UI_EDIT_SERVICE and UI_EDIT_NEW_NAME for a throwaway free web service")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Services")
        driver.openRow(named: service)
        openActionsItem("editServiceButton", in: app)

        let save = app.buttons["editServiceSave"]
        XCTAssertTrue(save.waitForExistence(timeout: AppDriver.timeout), "No Edit sheet")
        XCTAssertFalse(save.isEnabled, "Save is enabled before anything changed")
        driver.screenshot("edit-sheet")

        replaceText(in: app.textFields["editServiceName"], with: newName)
        let autoDeploy = app.switches["editServiceAutoDeploy"]
        XCTAssertEqual(autoDeploy.value as? String, "1", "Auto-deploy should start on")
        autoDeploy.switches.firstMatch.exists ? autoDeploy.switches.firstMatch.tap() : autoDeploy.tap()
        XCTAssertEqual(autoDeploy.value as? String, "0", "Auto-deploy didn't turn off")
        replaceText(in: app.textFields["editServiceStartCommand"], with: "NODE_ENV=production node app.js")

        let targetPlan = AppDriver.value("UI_EDIT_PLAN")
        if let targetPlan {
            let plan = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Plan'")).firstMatch
            for _ in 0..<4 where !plan.isHittable { app.swipeUp() }
            plan.tap()
            let choice = app.buttons[targetPlan].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: AppDriver.timeout), "\(targetPlan) isn't offered")
            XCTAssertFalse(app.buttons["Free"].exists, "Free is offered to a paid service")
            choice.tap()
        } else {
            let note = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'A free service'")).firstMatch
            XCTAssertTrue(note.exists, "A free service should show the note, not a plan picker")
        }
        XCTAssertTrue(save.isEnabled, "Save is still disabled after the edits")
        driver.screenshot("edit-filled")
        save.tap()

        if targetPlan != nil {
            let confirm = app.buttons["Change Plan"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "The plan change wasn't confirmed first")
            driver.screenshot("plan-confirmation")
            confirm.tap()
        }

        // The sheet closes only when Render accepts the save; a failure keeps it open with the message.
        // Watch the sheet's title, not Save: a spinner replaces Save as soon as the save starts.
        let gone = NSPredicate(format: "exists == false")
        let sheet = app.navigationBars["Edit Service"]
        let closed = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: sheet)], timeout: 30)
        if closed != .completed {
            driver.screenshot("edit-failed")
            XCTFail("The Edit sheet didn't close: \(app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))")
        }
        XCTAssertTrue(app.navigationBars[newName].waitForExistence(timeout: AppDriver.timeout), "The screen doesn't show the new name")
        driver.screenshot("edited")
    }

    func testDeleteService() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Deletes a real service; set UI_ALLOW_WRITES=1")
        guard let service = AppDriver.value("UI_DELETE_SERVICE") else {
            throw XCTSkip("Set UI_DELETE_SERVICE to a throwaway service")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Services")
        let row = app.cells.containing(.staticText, identifier: service).firstMatch
        driver.openRow(named: service)
        openActionsItem("deleteServiceButton", in: app)

        let confirm = app.buttons["deleteConfirmButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "No confirmation sheet")
        XCTAssertFalse(confirm.isEnabled, "Delete is enabled before the name is typed")
        let typed = app.textFields["deleteConfirmName"]
        typed.tap()
        typed.typeText(service)
        XCTAssertTrue(confirm.isEnabled, "Delete is still disabled after typing \(service)")
        driver.screenshot("delete-sheet")
        confirm.tap()

        // The screen closes back to the list, which no longer shows the service.
        XCTAssertTrue(app.tabBars.buttons["Services"].waitForExistence(timeout: 30))
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: row)], timeout: 30), .completed,
                       "\(service) is still in the list")
        XCTAssertFalse(app.navigationBars[service].exists, "The deleted service's screen is still open")
        driver.screenshot("deleted")
    }

    private func openActionsItem(_ identifier: String, in app: XCUIApplication) {
        let actions = app.buttons["Actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: AppDriver.timeout), "No Actions menu")
        // The menu is disabled until the service loads.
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
