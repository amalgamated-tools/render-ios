import XCTest

/// Signs in, opens the Workspace sheet from the account menu, then Registry Credentials,
/// Dedicated IPs and Build Sources, saving a screenshot of each. Changes nothing.
///
/// `testCreateAndDeleteBuildSource` changes real data, so it needs `UI_ALLOW_WRITES=1`. It creates a
/// build source with a random name from `UI_BUILD_SOURCE_REPO` (default: Render's public
/// express-hello-world example), checks the taken-name hint, then deletes it; it touches nothing else.
/// Build sources are behind a Render feature flag, so the key must reach a workspace that has it;
/// elsewhere Render answers 403 and the test fails at Create.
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

    func testCreateAndDeleteBuildSource() throws {
        try XCTSkipUnless(AppDriver.value("UI_ALLOW_WRITES") == "1", "Creates and deletes a build source; set UI_ALLOW_WRITES=1")
        let name = "ui-throwaway-\(Int.random(in: 10_000...99_999))"
        let repo = AppDriver.value("UI_BUILD_SOURCE_REPO") ?? "https://github.com/render-examples/express-hello-world"
        let driver = AppDriver(self)
        driver.launch()
        try driver.signIn()
        driver.app.buttons["Account"].firstMatch.tap()
        let workspace = driver.app.buttons["Workspace"].firstMatch
        XCTAssertTrue(workspace.waitForExistence(timeout: AppDriver.timeout), "No Workspace item in the account menu")
        workspace.tap()
        try open("Build Sources", driver)

        // Create is held back until there's a name and a repo.
        let create = driver.app.buttons["createBuildSourceButton"]
        try openNewBuildSource(driver)
        XCTAssertFalse(create.isEnabled, "Create is enabled on an empty form")
        try type(name, into: "newBuildSourceName", driver)
        try type(repo, into: "newBuildSourceRepo", driver)
        XCTAssertTrue(create.isEnabled, "Create is still disabled with a name and a repo")
        driver.screenshot("new-build-source")
        create.tap()

        // The sheet closes onto the new source's screen.
        XCTAssertTrue(driver.app.navigationBars[name].waitForExistence(timeout: AppDriver.timeout), "\(name) didn't open after creating")
        XCTAssertTrue(driver.app.staticTexts["Builds"].waitForExistence(timeout: AppDriver.timeout), "No Builds section on the new source")
        driver.screenshot("build-source-created")

        // Back on the list, the same name is refused before sending, and the form says why.
        driver.app.navigationBars[name].buttons.firstMatch.tap()
        try openNewBuildSource(driver)
        try type(name.uppercased(), into: "newBuildSourceName", driver)
        try type(repo, into: "newBuildSourceRepo", driver)
        XCTAssertTrue(
            driver.app.staticTexts["A build source named \(name.uppercased()) already exists."].waitForExistence(timeout: 5),
            "No taken-name hint"
        )
        XCTAssertFalse(create.isEnabled, "Create is enabled for a taken name")
        driver.screenshot("taken-name")
        driver.app.navigationBars["New Build Source"].buttons["Cancel"].tap()

        // Delete it from its own screen.
        let row = driver.app.descendants(matching: .any).matching(identifier: "buildSourceRow")
            .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: AppDriver.timeout), "\(name) isn't listed")
        row.tap()
        let menu = driver.app.buttons["buildSourceMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: AppDriver.timeout), "No build source menu")
        menu.tap()
        driver.app.buttons["Delete"].firstMatch.tap()
        let confirm = driver.app.buttons["deleteConfirmButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: AppDriver.timeout), "No confirmation sheet")
        try type(name, into: "deleteConfirmName", driver)
        confirm.tap()
        XCTAssertTrue(
            driver.app.staticTexts["Build Source Deleted"].waitForExistence(timeout: AppDriver.timeout),
            "\(name) wasn't deleted"
        )
        driver.screenshot("build-source-deleted")
    }

    private func openNewBuildSource(_ driver: AppDriver) throws {
        let button = driver.app.buttons["newBuildSourceButton"]
        XCTAssertTrue(button.waitForExistence(timeout: AppDriver.timeout), "No New Build Source button")
        button.tap()
        XCTAssertTrue(driver.app.navigationBars["New Build Source"].waitForExistence(timeout: AppDriver.timeout), "The New Build Source sheet didn't open")
    }

    private func type(_ text: String, into identifier: String, _ driver: AppDriver) throws {
        let field = driver.app.textFields[identifier].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: AppDriver.timeout), "No \(identifier) field")
        field.tap()
        field.typeText(text)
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
