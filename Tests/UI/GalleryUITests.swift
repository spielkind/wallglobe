import XCTest

final class GalleryUITests: XCTestCase {
    @MainActor
    func testGalleryAndStatusMenu() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--test-gallery", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }

        let icon = app.statusItems["gallery.status"]
        XCTAssertTrue(icon.waitForExistence(timeout: 10))
        icon.click()
        let recent = app.staticTexts["Eye of the Sahara"]
        let older = app.staticTexts["Southeast Asia at night"]
        XCTAssertTrue(recent.waitForExistence(timeout: 10))
        app.buttons["Older image"].click()
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        app.buttons["Newer image"].click()
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))

        // Exercise both transitions: back from the nonactivating panel and back from Settings.
        for _ in 0..<2 {
            let settings = icon.menuItems["Settings…"]
            icon.hover()
            XCTAssertTrue(icon.isHittable)
            XCUIElement.perform(withKeyModifiers: .control) {
                icon.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            }
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.click()
            let window = app.windows["Wallglobe Settings"]
            XCTAssertTrue(window.waitForExistence(timeout: 5))
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        }

        icon.click()
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        app.buttons["Share…"].click()
        let picker = app.popovers.firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(recent.exists)
        recent.click()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(recent.exists)

        app.typeKey("s", modifierFlags: .command)
        let save = app.windows["save-panel"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.buttons["CancelButton"].click()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5))
    }
}
