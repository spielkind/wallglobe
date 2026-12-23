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

        // Back past the end of the feed (2 images), through the 10 downloaded ones, and on to the newest again.
        XCTAssertTrue(app.staticTexts["1 of 12"].waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        for i in 1...10 {
            if i.isMultiple(of: 2) { app.buttons["Older image"].click() } else { app.typeKey(.leftArrow, modifierFlags: []) }
            XCTAssertTrue(app.staticTexts["Archived \(i)"].waitForExistence(timeout: 5))
        }
        XCTAssertTrue(app.staticTexts["12 of 12"].exists)
        XCTAssertFalse(app.buttons["Older image"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["12 of 12"].waitForNonExistence(timeout: 5))
        icon.click()
        XCTAssertTrue(app.staticTexts["Archived 10"].waitForExistence(timeout: 5), "the place is kept")
        for _ in 1...11 { app.typeKey(.rightArrow, modifierFlags: []) }
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Newer image"].isEnabled)

        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(recent.waitForNonExistence(timeout: 5))

        // Another region, chosen on the picture: the gallery stays open and shows its newest image.
        icon.click()
        let feed = app.descendants(matching: .any)["Source and region"].firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(older.waitForExistence(timeout: 5))
        feed.click()
        let germany = app.menuItems["German (Germany)"].firstMatch
        XCTAssertTrue(germany.waitForExistence(timeout: 5))
        germany.click()
        XCTAssertTrue(app.staticTexts["1 of 12"].waitForExistence(timeout: 10))
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertEqual(feed.value as? String, "Bing · Germany")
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
