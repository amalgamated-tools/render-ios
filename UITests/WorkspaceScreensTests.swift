import XCTest

/// Signs in, opens the Workspace sheet from the account menu, then Registry Credentials,
/// Dedicated IPs and Build Sources, saving a screenshot of each. Changes nothing.
@MainActor
final class WorkspaceScreensTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testBrowseWorkspaceScreens() throws {
        let driver = AppDriver(self)
        driver.launch()
        try driver.signIn()

        let account = driver.app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: AppDriver.timeout), "No account menu")
        account.tap()
        let workspace = driver.app.buttons["Workspace"].firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: AppDriver.timeout), "No Workspace item in the account menu")
        workspace.tap()

        try open("Registry Credentials", driver)
        driver.screenshot("registry-credentials")
        driver.app.navigationBars.buttons.firstMatch.tap()

        try open("Dedicated IPs", driver)
        driver.screenshot("dedicated-ips")
        driver.app.navigationBars.buttons.firstMatch.tap()

        try open("Build Sources", driver)
        driver.screenshot("build-sources")
        // The workspace may have no build sources: then the empty state is what there is to check.
        let source = driver.app.descendants(matching: .any).matching(identifier: "buildSourceRow").firstMatch
        let emptyState = driver.app.staticTexts["No Build Sources"]
        // `open` only waits out a spinner it sees, so the list may not have loaded yet.
        let settled = expectation(for: NSPredicate { _, _ in source.exists || emptyState.exists }, evaluatedWith: nil)
        wait(for: [settled], timeout: AppDriver.timeout)
        if emptyState.exists {
            XCTAssertFalse(source.exists, "Build Sources shows both the empty state and a source")
        } else {
            source.tap()
            XCTAssertTrue(driver.app.staticTexts["Builds"].waitForExistence(timeout: AppDriver.timeout), "No Builds section on the build source")
            driver.screenshot("build-source")
        }
    }

    /// Taps a row on the Workspace sheet and waits for its screen to finish loading.
    private func open(_ title: String, _ driver: AppDriver) throws {
        var row = driver.app.buttons[title].firstMatch
        if !row.waitForExistence(timeout: AppDriver.timeout) {
            driver.app.swipeUp()
            row = driver.app.buttons[title].firstMatch
        }
        XCTAssertTrue(row.waitForExistence(timeout: AppDriver.timeout), "No \(title) row on the Workspace sheet")
        row.tap()
        XCTAssertTrue(driver.app.navigationBars[title].waitForExistence(timeout: AppDriver.timeout), "\(title) didn't open")
        let spinner = driver.app.activityIndicators.firstMatch
        if spinner.exists {
            let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: spinner)
            wait(for: [gone], timeout: AppDriver.timeout)
        }
    }
}
