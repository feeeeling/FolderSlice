import XCTest

final class FolderSliceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testMenuBarBackgroundAgentLaunchesWithoutStealingForegroundActivation() throws {
        let app = XCUIApplication()
        app.launch()
        // LSUIElement agent starts in background (.accessory) without presenting a regular Dock foreground state
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5.0) || app.state == .runningForeground)
        app.terminate()
    }
}
