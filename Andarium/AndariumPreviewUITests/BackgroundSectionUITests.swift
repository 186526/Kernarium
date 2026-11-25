// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Home's Background section in the Simulator preview: one row, "When you
/// leave", whose menu offers the choices that work on the image (Pause Android
/// and Keep media playing, on an image that passes Android's media through)
/// with the choice in force under the title and its note under the panel; and
/// no section on an image that cannot pass the media through.
final class BackgroundSectionUITests: XCTestCase {
    private static let identifier = "home-background-menu"
    private static let pauseNote = "Android pauses when you leave Andarium and carries on when you return."
    private static let mediaNote =
        "When an Android app is playing music, a podcast or other media, it keeps playing after you leave, with its controls on the Lock Screen and in Control Center. Games and other apps pause."

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ screen: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", screen]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "\(screen) did not open")
        return app
    }

    private func row(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[Self.identifier]
    }

    private func text(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// Scrolls Home until `element` can be tapped, clear of the Start bar.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start")).firstMatch
        var swipes = 0
        func clear() -> Bool {
            element.exists && element.isHittable && (!start.exists || element.frame.maxY <= start.frame.minY)
        }
        while !clear(), swipes < 12 {
            _ = element.waitForExistence(timeout: swipes == 0 ? 10 : 1)
            if clear() { break }
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(clear(), "\(element) is not on screen, clear of Start")
    }

    private func value(_ element: XCUIElement) -> String { (element.value as? String) ?? "none" }

    /// A choice of the open menu, whatever element type UIKit gives it.
    private func choice(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    @MainActor
    func testTheRowShowsTheDefaultChoiceAndItsNote() {
        let app = launch("home-background")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(row.label, "When you leave")
        XCTAssertEqual(value(row), "Keep media playing")
        XCTAssertTrue(text(Self.mediaNote, in: app).waitForExistence(timeout: 5), "the note for Keep media playing")
        XCTAssertFalse(text(Self.pauseNote, in: app).exists)
    }

    @MainActor
    func testTheMenuOffersWhatWorksAndAChoiceChangesTheRowAndItsNote() {
        let app = launch("home-background")
        let row = row(app)
        reveal(row, in: app)
        row.tap()
        let pause = choice("Pause Android", in: app)
        XCTAssertTrue(pause.waitForExistence(timeout: 10), "the menu did not open")
        XCTAssertTrue(choice("Keep media playing", in: app).exists)
        // Picture in Picture and Keep running come with their own steps.
        XCTAssertFalse(choice("Picture in Picture", in: app).exists)
        XCTAssertFalse(choice("Keep running", in: app).exists)
        pause.tap()
        let paused = row.waitForExistence(timeout: 10) && waitForValue("Pause Android", of: row)
        XCTAssertTrue(paused, "the row says \(value(row))")
        XCTAssertTrue(text(Self.pauseNote, in: app).waitForExistence(timeout: 5), "the note for Pause Android")
        row.tap()
        let media = choice("Keep media playing", in: app)
        XCTAssertTrue(media.waitForExistence(timeout: 10))
        media.tap()
        XCTAssertTrue(waitForValue("Keep media playing", of: row), "the row says \(value(row))")
        XCTAssertTrue(text(Self.mediaNote, in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testTheChoiceInForceOfAGuestThatPausesIsPause() {
        let app = launch("home-background-pause")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(value(row), "Pause Android")
        XCTAssertTrue(text(Self.pauseNote, in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testAnImageThatCannotPassMediaThroughHasNoSection() {
        let app = launch("home-background-no-bridge")
        // Performance, which the section sits under, is there; the section is not.
        XCTAssertTrue(app.staticTexts["Virtual machine"].waitForExistence(timeout: 20))
        for _ in 0..<4 { app.swipeUp() }
        XCTAssertFalse(row(app).exists)
        XCTAssertFalse(text("Background", in: app).exists)
        XCTAssertFalse(text(Self.pauseNote, in: app).exists)
        XCTAssertFalse(text(Self.mediaNote, in: app).exists)
    }

    private func waitForValue(_ expected: String, of element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if value(element) == expected { return true }
            usleep(200_000)
        }
        return value(element) == expected
    }
}
