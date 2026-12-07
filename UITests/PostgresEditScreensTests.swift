import XCTest

/// Edits and deletes a real Postgres database through its screen's Actions menu.
///
/// Both change real data, so they need `UI_ALLOW_WRITES=1`, and each acts only on a database named
/// explicitly, never the first in the list:
///
/// - `testEditPostgres` needs `UI_EDIT_POSTGRES` naming a throwaway database on a current paid plan
///   with a fixed-size disk. It renames it to `UI_EDIT_NEW_NAME`. With `UI_EDIT_PLAN` (the menu's
///   display name, such as `Basic 1Gb`) it also changes the plan, and with `UI_EDIT_GROW_DISK=1` it
///   grows the disk to the next multiple of 5 GB; either one asks for confirmation first.
/// - `testDeletePostgres` needs `UI_DELETE_POSTGRES` naming a throwaway database. It deletes it
///   through the type-the-name sheet and checks the screen closes and the row is gone.
///
/// They're separate so the edit can be checked against the API before the database is deleted.
@MainActor
final class PostgresEditScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testEditPostgres() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Edits a real database; set UI_ALLOW_WRITES=1")
        guard let database = AppDriver.value("UI_EDIT_POSTGRES"), let newName = AppDriver.value("UI_EDIT_NEW_NAME") else {
            throw XCTSkip("Set UI_EDIT_POSTGRES and UI_EDIT_NEW_NAME for a throwaway database")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Postgres")
        driver.openRow(named: database)
        openActionsItem("editPostgresButton", in: app)

        let save = app.buttons["editPostgresSave"]
        XCTAssertTrue(save.waitForExistence(timeout: AppDriver.timeout), "No Edit sheet")
        XCTAssertFalse(save.isEnabled, "Save is enabled before anything changed")
        driver.screenshot("postgres-edit-sheet")

        replaceText(in: app.textFields["editPostgresName"], with: newName)

        let targetPlan = AppDriver.value("UI_EDIT_PLAN")
        if let targetPlan {
            let plan = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Plan'")).firstMatch
            XCTAssertTrue(plan.waitForExistence(timeout: AppDriver.timeout), "No plan picker")
            plan.tap()
            let choice = app.buttons[targetPlan].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: AppDriver.timeout), "\(targetPlan) isn't offered")
            XCTAssertFalse(app.buttons["Free"].exists, "Free is offered to a paid database")
            choice.tap()
        }
        let growDisk = AppDriver.value("UI_EDIT_GROW_DISK") == "1"
        if growDisk {
            let stepper = app.steppers["editPostgresDisk"]
            for _ in 0..<4 where !stepper.isHittable { app.swipeUp() }
            XCTAssertTrue(stepper.exists, "No disk stepper")
            // Stepper buttons carry their role in the label, not the identifier.
            let decrement = stepper.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'decrement'")).firstMatch
            let increment = stepper.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'increment'")).firstMatch
            let size = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' GB'")).firstMatch
            let before = size.label
            // At the current size, decrement must do nothing: Render can't shrink a disk.
            decrement.tap()
            XCTAssertEqual(size.label, before, "The disk could be made smaller than it is")
            increment.tap()
            XCTAssertNotEqual(size.label, before, "Increment didn't grow the disk")
        }
        XCTAssertTrue(save.isEnabled, "Save is still disabled after the edits")
        driver.screenshot("postgres-edit-filled")
        save.tap()

        if targetPlan != nil || growDisk {
            let confirm = app.buttons["Save Changes"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "The cost change wasn't confirmed first")
            driver.screenshot("postgres-cost-confirmation")
            confirm.tap()
        }

        // The sheet closes only when Render accepts the save; a failure keeps it open with the message.
        // Watch the sheet's title, not Save: a spinner replaces Save as soon as the save starts.
        let gone = NSPredicate(format: "exists == false")
        let sheet = app.navigationBars["Edit Database"]
        let closed = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: sheet)], timeout: 30)
        if closed != .completed {
            driver.screenshot("postgres-edit-failed")
            XCTFail("The Edit sheet didn't close: \(app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))")
        }
        XCTAssertTrue(app.navigationBars[newName].waitForExistence(timeout: AppDriver.timeout), "The screen doesn't show the new name")
        driver.screenshot("postgres-edited")
    }

    func testDeletePostgres() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Deletes a real database; set UI_ALLOW_WRITES=1")
        guard let database = AppDriver.value("UI_DELETE_POSTGRES") else {
            throw XCTSkip("Set UI_DELETE_POSTGRES to a throwaway database")
        }
        let driver = AppDriver(self)
        let app = driver.app
        driver.launch()
        try driver.signIn()
        driver.openTab("Postgres")
        let row = app.cells.containing(.staticText, identifier: database).firstMatch
        driver.openRow(named: database)
        openActionsItem("deletePostgresButton", in: app)

        let confirm = app.buttons["deleteConfirmButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "No confirmation sheet")
        XCTAssertFalse(confirm.isEnabled, "Delete is enabled before the name is typed")
        let typed = app.textFields["deleteConfirmName"]
        typed.tap()
        typed.typeText(database)
        XCTAssertTrue(confirm.isEnabled, "Delete is still disabled after typing \(database)")
        driver.screenshot("postgres-delete-sheet")
        confirm.tap()

        // The screen closes back to the list, which no longer shows the database.
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: app.navigationBars[database])], timeout: 30),
                       .completed, "The deleted database's screen is still open")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: row)], timeout: 30), .completed,
                       "\(database) is still in the list")
        driver.screenshot("postgres-deleted")
    }

    private func openActionsItem(_ identifier: String, in app: XCUIApplication) {
        let actions = app.buttons["Actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: AppDriver.timeout), "No Actions menu")
        // The menu is disabled until the database loads.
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
