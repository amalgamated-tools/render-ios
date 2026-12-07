import XCTest

/// Signs in, opens Sandboxes from the account menu, and opens a sandbox and a group, saving a
/// screenshot of each.
///
/// `testBrowseSandboxes` changes nothing. `UI_SANDBOX` picks the sandbox by name; without it the
/// first one opens, and without any sandboxes only the list and the first group are shown.
///
/// The write tests need `UI_ALLOW_WRITES=1` and act only on things named explicitly, never the
/// first one listed:
/// - `testSuspendAndTerminateSandbox` suspends `UI_TERMINATE_SANDBOX` if it's running, then
///   terminates it, which can't be undone. Point it only at a throwaway sandbox.
/// - `testDeleteSnapshot` deletes the snapshot named `UI_DELETE_SNAPSHOT`, from the group the list
///   shows first.
@MainActor
final class SandboxScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testBrowseSandboxes() throws {
        let driver = AppDriver(self)
        try openList(driver)
        driver.screenshot("sandboxes")

        if let name = AppDriver.value("UI_SANDBOX") {
            try openSandbox(named: name, driver)
            driver.screenshot("sandbox")
            driver.app.navigationBars.buttons.firstMatch.tap()
        } else if sandboxRows(driver).firstMatch.waitForExistence(timeout: 3) {
            sandboxRows(driver).firstMatch.tap()
            try waitForSandbox(driver)
            driver.screenshot("sandbox")
            driver.app.navigationBars.buttons.firstMatch.tap()
        }

        try openFirstGroup(driver)
        driver.screenshot("sandbox-group")
    }

    func testSuspendAndTerminateSandbox() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Terminates a real sandbox; set UI_ALLOW_WRITES=1")
        let name = try XCTUnwrap(AppDriver.value("UI_TERMINATE_SANDBOX"),
                                 "Set UI_TERMINATE_SANDBOX to a throwaway sandbox's name")
        let driver = AppDriver(self)
        try openList(driver)
        try openSandbox(named: name, driver)

        let suspend = driver.app.buttons["Suspend Sandbox"].firstMatch
        if suspend.waitForExistence(timeout: 3) {
            try confirm(suspend, driver)
            XCTAssertTrue(driver.app.staticTexts["Suspending."].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                          "Render didn't accept the suspend")
            // The screen keeps checking until Render reports the sandbox suspended.
            XCTAssertTrue(driver.app.staticTexts["Suspended"].firstMatch.waitForExistence(timeout: 120),
                          "The sandbox never showed as suspended")
            driver.screenshot("sandbox-suspended")
        }

        let terminate = driver.app.buttons["Terminate Sandbox"].firstMatch
        if !terminate.waitForExistence(timeout: 2) { driver.app.swipeUp() }
        XCTAssertTrue(terminate.waitForExistence(timeout: AppDriver.timeout), "No Terminate button")
        try confirm(terminate, driver, screenshot: "terminate-confirm")
        XCTAssertTrue(driver.app.staticTexts["Terminated."].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                      "Render didn't confirm the terminate")
        XCTAssertTrue(driver.app.staticTexts["Terminated"].firstMatch.waitForExistence(timeout: AppDriver.timeout))
        driver.screenshot("sandbox-terminated")

        // Back on the list, which shows active sandboxes, it's gone.
        driver.app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(driver.app.navigationBars["Sandboxes"].waitForExistence(timeout: AppDriver.timeout))
        XCTAssertFalse(sandboxRows(driver).containing(.staticText, identifier: name).firstMatch.exists)
    }

    func testStopExecution() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Stops a real command; set UI_ALLOW_WRITES=1")
        let name = try XCTUnwrap(AppDriver.value("UI_STOP_SANDBOX"),
                                 "Set UI_STOP_SANDBOX to a throwaway sandbox with a command running")
        let driver = AppDriver(self)
        try openList(driver)
        try openSandbox(named: name, driver)

        let rows = driver.app.descendants(matching: .any).matching(identifier: "sandboxExecutionRow")
        let running = rows.containing(.staticText, identifier: "Running").firstMatch
        if !running.waitForExistence(timeout: AppDriver.timeout) { driver.app.swipeUp() }
        XCTAssertTrue(running.waitForExistence(timeout: AppDriver.timeout), "No running execution")
        running.tap()

        let stop = driver.app.buttons["Stop Execution"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: AppDriver.timeout), "No Stop button")
        driver.screenshot("execution-running")
        try confirm(stop, driver)
        XCTAssertTrue(driver.app.staticTexts["Stopped."].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                      "Render didn't confirm the stop")
        XCTAssertTrue(driver.app.buttons["Stop Execution"].waitForNonExistence(timeout: AppDriver.timeout),
                      "The execution still shows as running")
        driver.screenshot("execution-stopped")
    }

    func testDeleteSnapshot() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Deletes a real snapshot; set UI_ALLOW_WRITES=1")
        let name = try XCTUnwrap(AppDriver.value("UI_DELETE_SNAPSHOT"), "Set UI_DELETE_SNAPSHOT to a throwaway snapshot's name")
        let driver = AppDriver(self)
        try openList(driver)
        try openFirstGroup(driver)

        let rows = driver.app.descendants(matching: .any).matching(identifier: "sandboxSnapshotRow")
        let row = rows.containing(.staticText, identifier: name).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: AppDriver.timeout), "No snapshot named \(name)")
        row.tap()

        let delete = driver.app.buttons["Delete Snapshot"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: AppDriver.timeout), "No Delete button")
        driver.screenshot("snapshot")
        try confirm(delete, driver)

        // The snapshot screen closes, back to the group, where the row is gone.
        XCTAssertTrue(driver.app.staticTexts["Deleted \(name)."].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                      "The group didn't report the delete")
        XCTAssertFalse(rows.containing(.staticText, identifier: name).firstMatch.exists)
        driver.screenshot("snapshot-deleted")
    }

    // MARK: - Helpers

    private func sandboxRows(_ driver: AppDriver) -> XCUIElementQuery {
        // The loading and empty rows are cells too; sandbox rows carry their own identifier.
        driver.app.descendants(matching: .any).matching(identifier: "sandboxRow")
    }

    private func openList(_ driver: AppDriver) throws {
        driver.launch()
        try driver.signIn()

        let account = driver.app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: AppDriver.timeout), "No account menu")
        account.tap()
        let item = driver.app.buttons["Sandboxes"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: AppDriver.timeout), "No Sandboxes item in the account menu")
        item.tap()

        XCTAssertTrue(driver.app.navigationBars["Sandboxes"].waitForExistence(timeout: AppDriver.timeout))
        let group = driver.app.descendants(matching: .any).matching(identifier: "sandboxGroupRow").firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: AppDriver.timeout), "The sandbox list didn't load")
    }

    private func openSandbox(named name: String, _ driver: AppDriver) throws {
        let row = sandboxRows(driver).containing(.staticText, identifier: name).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: AppDriver.timeout), "No sandbox named \(name)")
        row.tap()
        try waitForSandbox(driver)
    }

    private func waitForSandbox(_ driver: AppDriver) throws {
        XCTAssertTrue(driver.app.staticTexts["Time Limit"].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                      "The sandbox screen didn't open")
    }

    private func openFirstGroup(_ driver: AppDriver) throws {
        let group = driver.app.descendants(matching: .any).matching(identifier: "sandboxGroupRow").firstMatch
        if !group.waitForExistence(timeout: 2) { driver.app.swipeUp() }
        XCTAssertTrue(group.waitForExistence(timeout: AppDriver.timeout), "No sandbox groups")
        group.tap()
        XCTAssertTrue(driver.app.staticTexts["Concurrency Limit"].firstMatch.waitForExistence(timeout: AppDriver.timeout),
                      "The group screen didn't open")
    }

    /// Taps a button that asks first, then the dialog's button of the same title.
    private func confirm(_ button: XCUIElement, _ driver: AppDriver, screenshot: String? = nil) throws {
        let title = button.label
        // Captured now: once the dialog is up, `button` may resolve to the dialog's copy instead.
        let listButtonFrame = button.frame
        button.tap()
        let matches = driver.app.buttons.matching(identifier: title)
        XCTAssertTrue(matches.element(boundBy: 1).waitForExistence(timeout: AppDriver.timeout), "No confirmation")
        if let screenshot { driver.screenshot(screenshot) }
        let confirm = try XCTUnwrap(matches.allElementsBoundByIndex.first { $0.isHittable && $0.frame != listButtonFrame },
                                    "Can't find the confirmation's button")
        confirm.tap()
    }
}
