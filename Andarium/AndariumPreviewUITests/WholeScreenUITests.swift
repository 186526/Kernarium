// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Home's "Whole screen" in the Simulator preview, in the Virtual machine group beside Resolution.
/// The row is one element as VoiceOver reaches it, its switch, which carries the title (the application's own
/// target checks the accessibility tree too, in `WholeScreenSwitchTests`). It is there only where the
/// display folds, so the iPhone Duo Simulator runs the tests of the row and every other device runs the one that
/// finds no row.
final class WholeScreenUITests: XCTestCase {
    private static let title = "Whole screen"
    private static let theDuo = "iPhone19,4"

    override func setUp() {
        continueAfterFailure = false
    }

    private var onTheDuo: Bool {
        ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == Self.theDuo
    }

    /// Home, once it is up: Resolution's Change button is on the screen.
    @MainActor
    private func launchHome() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", "home"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "Home did not open")
        XCTAssertTrue(app.buttons["home-resolution-change"].waitForExistence(timeout: 20), "Home has no Resolution row")
        return app
    }

    /// The row carries the switch's identifier, and so does the switch inside it: the first match is the row.
    @MainActor
    private func rowSwitch(in app: XCUIApplication) -> XCUIElement {
        app.switches["home-whole-screen-switch"].firstMatch
    }

    @MainActor
    func testTheRowIsItsSwitchAloneAndFollowsResolution() throws {
        try XCTSkipUnless(onTheDuo, "only the iPhone Duo folds, and shows the row")
        let app = launchHome()
        let toggle = rowSwitch(in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Home has no switch for the whole screen")
        XCTAssertEqual(toggle.label, Self.title)
        XCTAssertNotNil(toggle.value as? String, "the switch states no value")
        XCTAssertTrue(toggle.isHittable, "the switch is not on the screen")
        // No note and no button for one: the title is the switch's label and nothing else of the row is a stop.
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "whole screen")).count, 0)
        XCTAssertFalse(app.staticTexts["Available for iPhone Duo"].exists)
        // It follows Resolution's Change button and comes before Storage's Resize: the row is in that group.
        let resolution = app.buttons["home-resolution-change"]
        XCTAssertGreaterThan(toggle.frame.minY, resolution.frame.minY, "the row is above Resolution")
        let storage = app.buttons["home-storage-resize"]
        if storage.exists { XCTAssertLessThan(toggle.frame.minY, storage.frame.minY, "the row is below Storage") }
    }

    @MainActor
    func testTheSwitchTurnsOffAndOn() throws {
        try XCTSkipUnless(onTheDuo, "only the iPhone Duo folds, and shows the row")
        let app = launchHome()
        let row = rowSwitch(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Home has no switch for the whole screen")
        // The row is one element, which reads the switch's value; the switch inside it takes the touch and states
        // the value first.
        let control = row.switches.firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 10), "the row has no switch inside it")
        // A touch in the first moments after the launch is lost: the preview is still putting its state in place.
        Thread.sleep(forTimeInterval: 2)
        let before = control.value as? String ?? ""
        let after = before == "1" ? "0" : "1"
        // The switch is tapped until its value follows, at most four times, reading the value before each tap so
        // that a late turn is not undone: a Simulator on a Mac under heavy load now and then ignores a touch that
        // reached the right place, for a few seconds.
        func flip(to value: String) {
            for _ in 0..<4 {
                if (control.value as? String) == value { break }
                control.tap()
                let done = expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: control)
                if XCTWaiter().wait(for: [done], timeout: 3) == .completed { break }
            }
            XCTAssertEqual(control.value as? String, value, "a tap did not turn the switch to \(value)")
            Thread.sleep(forTimeInterval: 1)
        }
        flip(to: after)
        XCTAssertEqual(row.value as? String, after, "the row reads \(String(describing: row.value)) after the switch turned")
        flip(to: before)
    }

    @MainActor
    func testADisplayThatDoesNotFoldHasNoRow() throws {
        try XCTSkipIf(onTheDuo, "the iPhone Duo folds and shows the row")
        let app = launchHome()
        XCTAssertFalse(rowSwitch(in: app).exists, "this display does not fold and has the row")
        XCTAssertFalse(app.staticTexts[Self.title].exists, "this display does not fold and says the title")
    }
}
