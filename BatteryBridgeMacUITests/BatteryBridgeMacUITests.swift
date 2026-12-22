import XCTest

final class BatteryBridgeMacUITests: XCTestCase {
    @MainActor
    func testMenuAndSettings() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launch()
        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        item.click()
        XCTAssertTrue(app.buttons["Pair iPhone"].waitForExistence(timeout: 5))
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.exists)
        settings.click()
        let threshold = app.descendants(matching: .any)["lowBatteryAlert"].firstMatch
        XCTAssertTrue(threshold.waitForExistence(timeout: 5))
    }
}
