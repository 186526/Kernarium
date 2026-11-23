// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// The text message bar over an iPad's keyboard in the Simulator preview: with the keyboard docked the
/// bar sits on it, and with the keyboard floating, which sits wherever the person put it and which the
/// system reports as a band at the bottom of the screen, the bar rises clear of it, so Send is never
/// under a key. `-screen sms-bar-typing` is the bar over the running session with a message typed.
/// The keyboard's state is the Simulator's own and stays across launches, so each test puts it where
/// it needs it and gives it back docked.
final class TextBarKeyboardUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch() throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "only an iPad has a floating keyboard")
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", "sms-bar-typing"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "the text bar did not open")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20), "the message box did not take the keyboard")
        return app
    }

    /// Whether the keyboard is narrower than the screen: a floating one is, a docked one spans it.
    @MainActor
    private func isFloating(_ keyboard: XCUIElement, in app: XCUIApplication) -> Bool {
        keyboard.frame.width < app.frame.width - 1
    }

    /// The dots under a floating keyboard's keys, which the person drags it by and presses for its menu. The
    /// keyboard's frame stops above them.
    @MainActor
    private func handle(of keyboard: XCUIElement, in app: XCUIApplication) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: keyboard.frame.midX, dy: keyboard.frame.maxY + 31))
    }

    /// Puts the keyboard where the test needs it, a bounded number of times: floating with the pinch the system
    /// takes for it, docked with the "Full" of the menu the handle opens, then with the pinch apart if the
    /// menu did not take. Whether it got there.
    @MainActor
    @discardableResult
    private func putKeyboard(floating: Bool, in app: XCUIApplication) -> Bool {
        let keyboard = app.keyboards.firstMatch
        for attempt in 0..<4 where keyboard.exists && isFloating(keyboard, in: app) != floating {
            if floating {
                keyboard.pinch(withScale: 0.4, velocity: -1)
            } else if attempt % 2 == 0 {
                handle(of: keyboard, in: app).press(forDuration: 0.8)
                let full = app.buttons["Full"].firstMatch
                if full.waitForExistence(timeout: 3) { full.tap() }
            } else {
                keyboard.pinch(withScale: 2.5, velocity: 2)
            }
            // The keyboard takes a moment to land, and the bar to follow it.
            _ = XCTWaiter.wait(for: [expectation(description: "the keyboard lands")], timeout: 2.5)
        }
        return keyboard.exists && isFloating(keyboard, in: app) == floating
    }

    /// The bar's controls, each of which must be where a finger can reach it.
    @MainActor
    private func controls(in app: XCUIApplication) -> [(name: String, element: XCUIElement)] {
        ["Close": "close", "From": "sender", "message": "text", "Send": "send"].sorted { $0.key < $1.key }.map { name, id in
            (name, app.descendants(matching: .any)["text-message-\(id)"].firstMatch)
        }
    }

    @MainActor
    func testWithTheKeyboardDockedTheBarSitsOnItAsItAlwaysDid() throws {
        let app = try launch()
        XCTAssertTrue(putKeyboard(floating: false, in: app), "the keyboard did not dock")
        let keyboard = app.keyboards.firstMatch
        for (name, element) in controls(in: app) {
            XCTAssertTrue(element.waitForExistence(timeout: 10), "no \(name)")
            XCTAssertLessThanOrEqual(element.frame.maxY, keyboard.frame.minY, "\(name) is under the docked keyboard")
        }
        // On the keyboard: Send is a short way above its top (the keyboard's shortcut bar, the bar's own
        // margins), not lifted away from it.
        let send = app.buttons["text-message-send"]
        XCTAssertLessThan(keyboard.frame.minY - send.frame.maxY, 120, "the bar left the docked keyboard")
    }

    @MainActor
    func testWithTheKeyboardFloatingNothingOfTheBarIsUnderIt() throws {
        let app = try launch()
        addTeardownBlock { [self] in putKeyboard(floating: false, in: app) }
        XCTAssertTrue(putKeyboard(floating: true, in: app), "the keyboard did not float")
        let keyboard = app.keyboards.firstMatch
        // Whatever the bar does, it does within the screen.
        for (name, element) in controls(in: app) {
            XCTAssertTrue(element.waitForExistence(timeout: 10), "no \(name)")
            XCTAssertFalse(element.frame.intersects(keyboard.frame), "\(name) at \(element.frame) is under the keyboard at \(keyboard.frame)")
            XCTAssertGreaterThanOrEqual(element.frame.minY, 0, "\(name) is off the screen")
        }
        // And on it, not floating above it by more than the keyboard's own bar and the margins.
        let send = app.buttons["text-message-send"]
        XCTAssertLessThan(keyboard.frame.minY - send.frame.maxY, 120, "the bar left the keyboard at \(keyboard.frame) for \(send.frame)")
    }

    @MainActor
    func testSendIsReachableOnceTheFloatingKeyboardIsDraggedOverIt() throws {
        let app = try launch()
        addTeardownBlock { [self] in putKeyboard(floating: false, in: app) }
        // From docked, so that it floats where it floats by default and not where an earlier test left it.
        XCTAssertTrue(putKeyboard(floating: false, in: app), "the keyboard did not dock")
        XCTAssertTrue(putKeyboard(floating: true, in: app), "the keyboard did not float")
        let keyboard = app.keyboards.firstMatch
        let send = app.buttons["text-message-send"]
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        // The person drags the keyboard by its handle, the dots under its keys, onto where Send is. The
        // keyboard's frame stops above the handle.
        let before = keyboard.frame
        let rest = send.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        handle(of: keyboard, in: app).press(
            forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: rest.midX, dy: rest.maxY + 30)))
        _ = XCTWaiter.wait(for: [expectation(description: "the keyboard lands")], timeout: 3)
        XCTAssertTrue(isFloating(keyboard, in: app), "the keyboard did not stay floating")
        XCTAssertNotEqual(keyboard.frame, before, "the keyboard did not move")
        XCTAssertTrue(keyboard.frame.intersects(rest), "the drag put the keyboard at \(keyboard.frame), not over where Send was at \(rest)")
        XCTAssertFalse(send.frame.intersects(keyboard.frame), "Send at \(send.frame) is under the keyboard at \(keyboard.frame)")
        // The system follows a keyboard that was moved by itself: the bar is on the keyboard and no higher.
        XCTAssertLessThan(keyboard.frame.minY - send.frame.maxY, 120, "the bar left the keyboard at \(keyboard.frame) for \(send.frame)")
        // A tap on Send sends: no key took it.
        send.tap()
        XCTAssertTrue(app.staticTexts["text-message-status"].waitForExistence(timeout: 10), "Send did not send")
    }
}
