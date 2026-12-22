import XCTest

final class BatteryBridgeIOSUITests: XCTestCase {
    @MainActor
    func testDashboardAndInvalidPairingCode() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launch()
        XCTAssertTrue(app.navigationBars["BatteryBridge"].waitForExistence(timeout: 10))
        let pair = app.buttons["Pair with Mac"]
        XCTAssertTrue(pair.exists)
        pair.tap()
        let field = app.secureTextFields["pairingCode"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("invalid")
        app.buttons["Pair"].tap()
        XCTAssertTrue(app.staticTexts["pairingFeedback"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["pairingFeedback"].label, "Paste the full pairing code from your Mac.")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(pair.waitForExistence(timeout: 5))
    }
}
