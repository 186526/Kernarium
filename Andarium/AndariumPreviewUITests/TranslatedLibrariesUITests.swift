// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// Home's AOT row in the Simulator preview: shown, between "120 Hz" and JIT in
/// the Performance section, in a build that carries the translated-code
/// framework (the preview plays one with `-screen home-aot`), absent from one
/// that does not (`home`), on by default, turned off and on again, and working
/// the same while the next start runs on the JIT engine, which uses the
/// translated code as gadgets do.
final class TranslatedLibrariesUITests: XCTestCase {
    private static let identifier = "home-aot-switch"
    private static let title = "AOT"
    private static let note = "Translated system libraries run faster. Turn off only to troubleshoot."

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ screen: String, _ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = previewTestLanguage + ["-screen", screen] + arguments
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "\(screen) did not open")
        return app
    }

    /// Scrolls Home until `element` is on screen and still: a row below the fold of a phone is drawn from
    /// the first frame, but a scroll brings it into reach. On a small screen (a folding phone's cover) a swipe
    /// is a page, more than the whole range Home scrolls, so a row that is hittable can lie under Start's bar,
    /// where a touch starts Android, or be scrolled past (Home's notes change height with the JIT's). The
    /// row counts when it ends above Start and has not moved for half a second; it is brought there by a
    /// drag of the distance it is off.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Start")).firstMatch
        let window = app.windows.firstMatch
        func clear() -> Bool {
            element.exists && element.isHittable && (!start.exists || element.frame.maxY <= start.frame.minY)
        }
        let deadline = Date().addingTimeInterval(90)
        var scrolls = 0
        while Date() < deadline, scrolls < 12 {
            if element.waitForExistence(timeout: scrolls == 0 ? 10 : 1) {
                if clear() {
                    let was = element.frame.minY
                    Thread.sleep(forTimeInterval: 0.5)
                    if clear(), abs(element.frame.minY - was) < 1 { break }
                    continue
                }
                // Not clear: drag by how far the row's middle is from the upper middle of the window.
                let height = window.frame.height
                let off = max(-height * 0.7, min(height * 0.7, element.frame.midY - (window.frame.minY + height * 0.4)))
                if abs(off) >= 30 {
                    let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5 + off / 2 / height))
                    let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5 - off / 2 / height))
                    from.press(forDuration: 0.05, thenDragTo: to)
                    Thread.sleep(forTimeInterval: 0.5)
                    scrolls += 1
                    continue
                }
            }
            app.swipeUp()
            scrolls += 1
        }
        XCTAssertTrue(
            clear(),
            "\(element) is not on screen, clear of Start: exists \(element.exists), hittable \(element.isHittable), frame \(element.frame), Start \(start.frame)",
            file: file, line: line)
    }

    /// A text by its whole label: an identifier query is bounded to 128
    /// characters.
    private func text(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func value(_ element: XCUIElement) -> String {
        (element.value as? String) ?? "none"
    }

    /// Taps where the row's control is, at its trailing end: the row reads as
    /// one switch for VoiceOver, and a touch on its words is not the control's.
    /// The control sits a fixed distance from the row's trailing edge, so on a
    /// row as wide as an iPad's a share of the width falls short of it: the
    /// place is the later of that share and the distance from the edge.
    private func tapControl(of row: XCUIElement) {
        let width = max(row.frame.width, 1)
        row.coordinate(withNormalizedOffset: CGVector(dx: max(0.88, 1 - 42 / width), dy: 0.5)).tap()
    }

    /// Turns the row's switch to `value` with one tap at the control's place (`turnSwitch`).
    @MainActor
    private func turn(_ row: XCUIElement, to value: String, _ message: String) {
        turnSwitch(row, to: value, message) { tapControl(of: row) }
    }

    @MainActor
    func testTheSwitchIsOnByDefaultAndTurnsOffAndOnAgain() {
        let app = launch("home-aot")
        let toggle = app.switches[Self.identifier].firstMatch
        reveal(toggle, in: app)
        XCTAssertEqual(value(toggle), "1", "AOT starts on")
        // VoiceOver reads the title and then the note, both as the label.
        XCTAssertEqual(toggle.label, "\(Self.title), \(Self.note)", "the switch's label is \(toggle.label)")
        XCTAssertTrue(text(Self.note, in: app).exists, "the note under the title is missing")

        turn(toggle, to: "0", "a tap did not turn AOT off")
        turn(toggle, to: "1", "a tap did not turn it back on")
    }

    @MainActor
    func testTheRowIsBetweenTheHundredAndTwentyHertzRowAndJit() {
        // A 12.9- or 13-inch iPad at its native size, its default, is not offered 120 Hz
        // (`AppModel.highRefreshOffered`); at 1.5 every Simulator's display is.
        let app = launch("home-aot", ["-displayScale", "1.5"])
        let toggle = app.switches[Self.identifier].firstMatch
        reveal(toggle, in: app)
        let refresh = app.switches["home-high-refresh-switch"].firstMatch
        let jit = app.switches["JIT"].firstMatch
        XCTAssertTrue(refresh.exists, "the 120 Hz row is missing")
        XCTAssertTrue(jit.exists, "the JIT row is missing")
        XCTAssertLessThan(refresh.frame.maxY, toggle.frame.minY, "the AOT row is not below 120 Hz")
        XCTAssertLessThan(toggle.frame.maxY, jit.frame.minY, "the AOT row is not above the JIT row")
        // Each setting is its own group, with its note beneath the panel.
        let refreshNote = text("Smoother motion, more battery use.", in: app)
        let aotNote = text(Self.note, in: app)
        XCTAssertTrue(refreshNote.exists && aotNote.exists, "a note is missing")
        XCTAssertTrue(
            refresh.frame.maxY < refreshNote.frame.minY && refreshNote.frame.maxY < toggle.frame.minY,
            "the 120 Hz note is not between its switch and the AOT switch")
        XCTAssertTrue(
            toggle.frame.maxY < aotNote.frame.minY && aotNote.frame.maxY < jit.frame.minY,
            "the AOT note is not between its switch and the JIT switch")
        // One section: a single Performance heading above the three rows.
        XCTAssertEqual(app.staticTexts.matching(identifier: "Performance").count, 1)
    }

    @MainActor
    func testTheSwitchShowsOffWhenItIsOff() {
        let app = launch("home-aot-off")
        let toggle = app.switches[Self.identifier].firstMatch
        reveal(toggle, in: app)
        XCTAssertEqual(value(toggle), "0")
    }

    @MainActor
    func testABuildWithoutTheFrameworkHasNoRow() {
        let app = launch("home")
        XCTAssertTrue(app.staticTexts["Virtual machine"].waitForExistence(timeout: 20), "Home did not open")
        XCTAssertFalse(app.switches[Self.identifier].firstMatch.exists, "a build without the libraries shows the row")
        XCTAssertFalse(text(Self.note, in: app).exists)
    }

    @MainActor
    func testWhileTheNextStartRunsOnTheJitTheRowWorksAsItDoesOnGadgets() {
        let app = launch("home-aot-jit")
        let toggle = app.switches[Self.identifier].firstMatch
        reveal(toggle, in: app)
        // The screen has the JIT on and a debugger attached, so the next start
        // runs on it; the row says what it says with the JIT off.
        let jit = app.switches["JIT"].firstMatch
        XCTAssertEqual(value(jit), "1", "the JIT is not on in this screen")
        XCTAssertTrue(text(Self.note, in: app).waitForExistence(timeout: 10), "the note is missing while JIT is on")
        XCTAssertEqual(toggle.label, "\(Self.title), \(Self.note)", "the switch's label is \(toggle.label)")
        XCTAssertTrue(toggle.isEnabled, "the switch is dimmed while the start runs on the JIT")
        XCTAssertEqual(value(toggle), "1", "AOT starts on with the JIT on")

        // The switch turns off and on again with the JIT on.
        turn(toggle, to: "0", "a tap did not turn AOT off while the start runs on the JIT")
        turn(toggle, to: "1", "a tap did not turn it back on while the start runs on the JIT")
        XCTAssertEqual(value(jit), "1", "the AOT switch changed the JIT row")
    }
}
