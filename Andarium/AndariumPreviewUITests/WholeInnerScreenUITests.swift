// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Settings' "Use the whole inner screen" as VoiceOver reaches it, read in the accessibility tree the way the
/// other preview tests read theirs: the switch and the button of its note are two elements, each with a label
/// (a button inside a toggle's label is part of the toggle's one element, which `WholeInnerScreenSwitchTests`
/// checks in the application's own target too). The row is there only where the display folds, so the
/// iPhone Duo Simulator runs these and every other device skips them.
final class WholeInnerScreenUITests: XCTestCase {
    private static let title = "Use the whole inner screen"

    override func setUp() {
        continueAfterFailure = false
    }

    /// The preview on the iPhone Duo Simulator, with the session's Settings open.
    @MainActor
    private func launchSettings() throws -> XCUIApplication {
        let machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        try XCTSkipUnless(machine == "iPhone19,4", "only the iPhone Duo folds, and shows the row (this is \(machine))")
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", "settings"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "Settings did not open")
        return app
    }

    /// The row's switch, scrolled to: it is a section low in a long list, which draws a row only once it is
    /// near the screen.
    @MainActor
    private func switchOfTheRow(in app: XCUIApplication) -> XCUIElement {
        let toggle = app.switches["wholeInnerDisplay"]
        var swipes = 0
        while !(toggle.waitForExistence(timeout: swipes == 0 ? 10 : 1) && toggle.isHittable), swipes < 12 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(toggle.exists && toggle.isHittable, "Settings has no switch for the whole inner screen on screen")
        return toggle
    }

    @MainActor
    func testTheSwitchAndItsNoteAreTwoLabelledElements() throws {
        let app = try launchSettings()
        let toggle = switchOfTheRow(in: app)
        XCTAssertEqual(toggle.label, Self.title)
        XCTAssertNotNil(toggle.value as? String, "the switch states no value")
        let note = app.buttons["wholeInnerDisplayInfo"]
        XCTAssertTrue(note.exists, "the note's button is no element of the tree")
        XCTAssertEqual(note.label, "About \(Self.title)")
        XCTAssertTrue(note.isHittable)
        XCTAssertFalse(
            toggle.frame.intersects(note.frame),
            "the switch's element \(toggle.frame) holds the note's button \(note.frame): VoiceOver reads them as one")
    }

    @MainActor
    func testTheSwitchTurnsOffAndOnAndTheNoteOpens() throws {
        let app = try launchSettings()
        let toggle = switchOfTheRow(in: app)
        let before = toggle.value as? String
        let control = toggle.switches.firstMatch
        (control.exists ? control : toggle).tap()
        let flipped = expectation(for: NSPredicate(format: "value != %@", before ?? ""), evaluatedWith: toggle)
        wait(for: [flipped], timeout: 10)
        (control.exists ? control : toggle).tap()
        let back = expectation(for: NSPredicate(format: "value == %@", before ?? ""), evaluatedWith: toggle)
        wait(for: [back], timeout: 10)
        let note = app.buttons["wholeInnerDisplayInfo"]
        XCTAssertTrue(note.isHittable)
        note.tap()
        XCTAssertTrue(app.staticTexts["Available for iPhone Duo"].waitForExistence(timeout: 10), "the note did not open")
    }
}
