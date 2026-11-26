// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Home's Background section in the Simulator preview: one row, "When you
/// leave", whose menu offers the choices that work on the device and the image
/// (Pause Android, Keep media playing on an image that passes Android's media
/// through, Picture in Picture and Keep running on an iPhone or an iPad) with
/// the choice in force under the title and its note under the panel; a Time
/// limit row while Keep running is chosen; and, in the session's Settings, the
/// same row, time limit and notes (the choice can change while Android runs)
/// with the Keep Running button under them.
final class BackgroundSectionUITests: XCTestCase {
    private static let identifier = "home-background-menu"
    private static let limitIdentifier = "home-background-time-limit"
    private static let pauseNote = "Android pauses when you leave Andarium and carries on when you return."
    private static let mediaNote =
        "When an Android app is playing music, a podcast or other media, it keeps playing after you leave, with its controls on the Lock Screen and in Control Center. Games and other apps pause."
    private static let pictureNote =
        "Android keeps running in a small window over your other apps. It uses as much battery as it does in front. Close the window to pause it."
    private static let keepRunningNote =
        "Before you leave, tap Keep Running in Settings. Android keeps working with its screen off until the time is up. iOS shows how long is left; you can stop it there, and iOS may end it early."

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
        // All four choices, on a device that supports them and an image that has the reader.
        XCTAssertTrue(choice("Keep media playing", in: app).exists)
        XCTAssertTrue(choice("Picture in Picture", in: app).exists)
        XCTAssertTrue(choice("Keep running", in: app).exists)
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
        XCTAssertFalse(limitRow(app).exists, "a time limit with Keep media playing")
    }

    @MainActor
    func testPictureInPictureAndKeepRunningChangeTheRowItsNoteAndTheTimeLimit() {
        let app = launch("home-background")
        let row = row(app)
        reveal(row, in: app)
        row.tap()
        let picture = choice("Picture in Picture", in: app)
        XCTAssertTrue(picture.waitForExistence(timeout: 10), "the menu did not open")
        picture.tap()
        XCTAssertTrue(waitForValue("Picture in Picture", of: row), "the row says \(value(row))")
        XCTAssertTrue(text(Self.pictureNote, in: app).waitForExistence(timeout: 5), "the note for Picture in Picture")
        XCTAssertFalse(limitRow(app).exists, "a time limit with Picture in Picture")

        row.tap()
        let keep = choice("Keep running", in: app)
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        keep.tap()
        XCTAssertTrue(waitForValue("Keep running", of: row), "the row says \(value(row))")
        XCTAssertTrue(text(Self.keepRunningNote, in: app).waitForExistence(timeout: 5), "the note for Keep running")
        let limit = limitRow(app)
        reveal(limit, in: app)
        XCTAssertEqual(limit.label, "Time limit")
        XCTAssertEqual(value(limit), "30 minutes")

        // The time is one of four, and the row says the one chosen.
        limit.tap()
        for title in ["15 minutes", "30 minutes", "1 hour", "2 hours"] {
            XCTAssertTrue(choice(title, in: app).waitForExistence(timeout: 10), "\(title) is not in the menu")
        }
        choice("2 hours", in: app).tap()
        XCTAssertTrue(waitForValue("2 hours", of: limit), "the time limit says \(value(limit))")
    }

    @MainActor
    func testTheKeepRunningChoiceShowsItsTimeLimitAndNote() {
        let app = launch("home-background-keep-running")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(value(row), "Keep running")
        let limit = limitRow(app)
        reveal(limit, in: app)
        XCTAssertEqual(value(limit), "30 minutes")
        XCTAssertTrue(text(Self.keepRunningNote, in: app).waitForExistence(timeout: 5))
    }

    @MainActor
    func testTheChoiceOfPictureInPictureShowsItsNoteAndNoTimeLimit() {
        let app = launch("home-background-picture")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(value(row), "Picture in Picture")
        XCTAssertTrue(text(Self.pictureNote, in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(limitRow(app).exists)
    }

    /// The offer follows the system's answer: a Mac whose system says it cannot
    /// show a Picture in Picture window has the two choices there were, and
    /// never a continued task. (The mock gives the answer; no Mac was asked.)
    @MainActor
    func testAMacThatCannotShowAWindowOffersPauseAndKeepMediaPlayingOnly() {
        let app = launch("home-background-mac")
        let row = row(app)
        reveal(row, in: app)
        row.tap()
        XCTAssertTrue(choice("Pause Android", in: app).waitForExistence(timeout: 10), "the menu did not open")
        XCTAssertTrue(choice("Keep media playing", in: app).exists)
        XCTAssertFalse(choice("Picture in Picture", in: app).exists)
        XCTAssertFalse(choice("Keep running", in: app).exists)
    }

    /// A Mac whose system says it can show the window is offered it, and still
    /// never a continued task or a time limit.
    @MainActor
    func testAMacThatCanShowAWindowOffersPictureInPictureButNeverKeepRunning() {
        let app = launch("home-background-mac-picture")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertFalse(limitRow(app).exists, "a time limit on a Mac")
        row.tap()
        XCTAssertTrue(choice("Pause Android", in: app).waitForExistence(timeout: 10), "the menu did not open")
        XCTAssertTrue(choice("Keep media playing", in: app).exists)
        XCTAssertTrue(choice("Picture in Picture", in: app).exists)
        XCTAssertFalse(choice("Keep running", in: app).exists)
    }

    /// The button is not the first thing in Settings: it has a Background section
    /// of its own, titled as Home's is, below the others.
    @MainActor
    func testSettingsKeepRunningButtonHasASectionOfItsOwnBelowTheOthers() {
        let app = launch("settings-keep-running")
        let button = app.buttons["settings-keep-running"]
        XCTAssertTrue(button.waitForExistence(timeout: 20), "no Keep Running button in Settings")
        let title = app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Background")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the section has no title")
        XCTAssertLessThanOrEqual(title.frame.maxY, button.frame.minY, "the title is under the button")
        // Android's Accessibility, the last of the others, is above it.
        let above = app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Accessibility")).firstMatch
        XCTAssertTrue(above.waitForExistence(timeout: 5), "no section above the Keep Running button")
        XCTAssertLessThan(above.frame.maxY, title.frame.minY, "Accessibility is not above the Background section")
        // Home's row is under the title, with the button after it.
        let row = settingsRow(app)
        XCTAssertTrue(row.exists, "no Background row in Settings")
        XCTAssertLessThan(title.frame.maxY, row.frame.minY, "the row is above the title")
        XCTAssertLessThan(row.frame.maxY, button.frame.minY, "the button is above the row")
    }

    private func settingsRow(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["settings-background-menu"]
    }

    private func settingsLimit(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["settings-background-time-limit"]
    }

    /// The row is Home's: the same title, the same four choices and notes.
    @MainActor
    func testSettingsHasHomesRowWithTheSameChoicesAndNotes() {
        let app = launch("settings-background-media")
        let row = settingsRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "no Background row in Settings")
        XCTAssertEqual(row.label, "When you leave")
        XCTAssertEqual(value(row), "Keep media playing")
        XCTAssertTrue(text(Self.mediaNote, in: app).waitForExistence(timeout: 5), "the note for Keep media playing")
        XCTAssertFalse(app.buttons["settings-keep-running"].exists)
        XCTAssertFalse(settingsLimit(app).exists)
        row.tap()
        XCTAssertTrue(choice("Pause Android", in: app).waitForExistence(timeout: 10), "the menu did not open")
        XCTAssertTrue(choice("Keep media playing", in: app).exists)
        XCTAssertTrue(choice("Picture in Picture", in: app).exists)
        XCTAssertTrue(choice("Keep running", in: app).exists)
        choice("Picture in Picture", in: app).tap()
        XCTAssertTrue(waitForValue("Picture in Picture", of: row), "the row says \(value(row))")
        XCTAssertTrue(text(Self.pictureNote, in: app).waitForExistence(timeout: 5), "the note for Picture in Picture")
        XCTAssertFalse(app.buttons["settings-keep-running"].exists)
        XCTAssertFalse(settingsLimit(app).exists)
    }

    /// Keep running chosen in Settings brings the time limit and, under it, the
    /// button that starts the stay.
    @MainActor
    func testChoosingKeepRunningInSettingsShowsTheTimeLimitAndTheButtonUnderIt() {
        let app = launch("settings-background-pause")
        let row = settingsRow(app)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        XCTAssertEqual(value(row), "Pause Android")
        XCTAssertFalse(app.buttons["settings-keep-running"].exists)
        row.tap()
        XCTAssertTrue(choice("Keep running", in: app).waitForExistence(timeout: 10), "the menu did not open")
        choice("Keep running", in: app).tap()
        XCTAssertTrue(waitForValue("Keep running", of: row), "the row says \(value(row))")
        let limit = settingsLimit(app)
        XCTAssertTrue(limit.waitForExistence(timeout: 5), "no Time limit row")
        XCTAssertEqual(value(limit), "30 minutes")
        let button = app.buttons["settings-keep-running"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "no Keep Running button")
        XCTAssertEqual(button.label, "Keep Running")
        XCTAssertLessThanOrEqual(row.frame.maxY, limit.frame.minY, "the time limit is not under the row")
        XCTAssertLessThanOrEqual(limit.frame.maxY, button.frame.minY, "the button is not under the time limit")
        // The time limit's menu works here as on Home.
        limit.tap()
        XCTAssertTrue(choice("1 hour", in: app).waitForExistence(timeout: 10), "the time limit menu did not open")
        choice("1 hour", in: app).tap()
        XCTAssertTrue(waitForValue("1 hour", of: limit), "the limit says \(value(limit))")
        // The note of the choice is the section's footer, under the button.
        let note = text(Self.keepRunningNote, in: app)
        var swipes = 0
        while !note.exists, swipes < 4 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(note.waitForExistence(timeout: 5), "the note for Keep running")
        XCTAssertLessThanOrEqual(button.frame.maxY, note.frame.minY, "the note is not under the button")
    }

    /// Another choice while the stay is on ends it, as the button's Stop does:
    /// the button and the time limit are gone with Keep running. Meanwhile the
    /// stay keeps the limit it was started with.
    @MainActor
    func testChoosingAnotherModeWhileTheStayIsOnEndsItAsStopDoes() {
        let app = launch("settings-keep-running-on")
        let button = app.buttons["settings-keep-running"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        XCTAssertEqual(button.label, "Stop Keeping Running")
        let limit = settingsLimit(app)
        XCTAssertTrue(limit.exists)
        XCTAssertFalse(limit.isEnabled, "the time limit can change under a stay that keeps its own")
        let row = settingsRow(app)
        row.tap()
        XCTAssertTrue(choice("Picture in Picture", in: app).waitForExistence(timeout: 10), "the menu did not open")
        choice("Picture in Picture", in: app).tap()
        XCTAssertTrue(waitForValue("Picture in Picture", of: row), "the row says \(value(row))")
        XCTAssertTrue(button.waitForNonExistence(timeout: 10), "the stay's button is still there")
        XCTAssertFalse(limit.exists)
    }

    @MainActor
    func testSettingsKeepRunningButtonStartsAndStopsTheStay() {
        let app = launch("settings-keep-running")
        let button = app.buttons["settings-keep-running"]
        XCTAssertTrue(button.waitForExistence(timeout: 20), "no Keep Running button in Settings")
        XCTAssertEqual(button.label, "Keep Running")
        button.tap()
        XCTAssertTrue(waitForLabel("Stop Keeping Running", of: button), "the button says \(button.label)")
        button.tap()
        XCTAssertTrue(waitForLabel("Keep Running", of: button), "the button says \(button.label)")
    }

    @MainActor
    func testSettingsShowsTheStayThatIsOn() {
        let app = launch("settings-keep-running-on")
        let button = app.buttons["settings-keep-running"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        XCTAssertEqual(button.label, "Stop Keeping Running")
    }

    @MainActor
    func testTheChoiceInForceOfAGuestThatPausesIsPause() {
        let app = launch("home-background-pause")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(value(row), "Pause Android")
        XCTAssertTrue(text(Self.pauseNote, in: app).waitForExistence(timeout: 5))
    }

    /// An image without the media reader has no Keep media playing, and a
    /// guest that chose it is in force as Pause; the other two choices need no
    /// image.
    @MainActor
    func testAnImageThatCannotPassMediaThroughOffersNoMediaChoice() {
        let app = launch("home-background-no-bridge")
        let row = row(app)
        reveal(row, in: app)
        XCTAssertEqual(value(row), "Pause Android")
        XCTAssertTrue(text(Self.pauseNote, in: app).waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(choice("Pause Android", in: app).waitForExistence(timeout: 10), "the menu did not open")
        XCTAssertFalse(choice("Keep media playing", in: app).exists)
        XCTAssertTrue(choice("Picture in Picture", in: app).exists)
        XCTAssertTrue(choice("Keep running", in: app).exists)
    }

    private func limitRow(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[Self.limitIdentifier]
    }

    private func waitForLabel(_ expected: String, of element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.label == expected { return true }
            usleep(200_000)
        }
        return element.label == expected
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
