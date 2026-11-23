// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Testing
@testable import AndariumCore

// Where the text message bar goes while the iPad's keyboard is not docked
// (`TextBarKeyboard`). The frames are what an 11-inch iPad Simulator reports
// in portrait (834 x 1210, iOS 27.2): a docked keyboard of 340 points, the
// hidden one, and the floating keyboard 334 x 335 with the system's own
// band of its height left at the bottom.
struct TextBarKeyboardTests {
    private let screen = CGRect(x: 0, y: 0, width: 834, height: 1210)

    // MARK: Which keyboards count as undocked

    @Test func aDockedKeyboardIsTheSafeAreasAndReportsNoFrame() {
        #expect(TextBarKeyboard.undockedFrame(CGRect(x: 0, y: 870, width: 834, height: 340), screen: screen) == nil)
        // The shortcut bar an iPad shows over a hardware keyboard is docked too.
        #expect(TextBarKeyboard.undockedFrame(CGRect(x: 0, y: 1141, width: 834, height: 69), screen: screen) == nil)
        // An iPhone's keyboard is always docked.
        let phone = CGRect(x: 0, y: 0, width: 390, height: 844)
        #expect(TextBarKeyboard.undockedFrame(CGRect(x: 0, y: 544, width: 390, height: 300), screen: phone) == nil)
    }

    @Test func aHiddenKeyboardReportsNoFrameHoweverTheSystemSaysIt() {
        #expect(TextBarKeyboard.undockedFrame(CGRect(x: 0, y: 1210, width: 834, height: 0), screen: screen) == nil)
        // A floating keyboard that goes reports an empty frame at the origin.
        #expect(TextBarKeyboard.undockedFrame(.zero, screen: screen) == nil)
    }

    @Test func aFloatingKeyboardReportsItsFrame() {
        let floating = CGRect(x: 250, y: 711.5, width: 334, height: 335)
        #expect(TextBarKeyboard.undockedFrame(floating, screen: screen) == floating)
        // Parked on the bottom edge it is still not docked: it does not span the screen.
        let parked = CGRect(x: 40, y: 880, width: 334, height: 330)
        #expect(TextBarKeyboard.undockedFrame(parked, screen: screen) == parked)
    }

    @Test func aKeyboardDetachedFromTheBottomOrSplitAndRaisedReportsItsFrame() {
        let detached = CGRect(x: 0, y: 640, width: 834, height: 340)
        #expect(TextBarKeyboard.undockedFrame(detached, screen: screen) == detached)
    }

    @Test func theScreenTurnedKeepsTheSameRules() {
        let landscape = CGRect(x: 0, y: 0, width: 1210, height: 834)
        #expect(TextBarKeyboard.undockedFrame(CGRect(x: 0, y: 494, width: 1210, height: 340), screen: landscape) == nil)
        let floating = CGRect(x: 400, y: 300, width: 334, height: 335)
        #expect(TextBarKeyboard.undockedFrame(floating, screen: landscape) == floating)
    }

    // MARK: How far the bar rises

    /// The overlay as the iPad Simulator lays it out while the keyboard floats: 580 wide (the bar and
    /// its margins), centred, and 875 high, the screen less the band the system reserves.
    private let container = CGSize(width: 580, height: 875)
    private let bar: CGFloat = 170

    @Test func noKeyboardOrAnEmptyOneLeavesTheBarWhereItIs() {
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: nil) == 0)
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: .zero) == 0)
        #expect(TextBarKeyboard.lift(container: .zero, bar: bar, keyboard: CGRect(x: 0, y: 0, width: 300, height: 300)) == 0)
        #expect(TextBarKeyboard.lift(container: container, bar: 0, keyboard: CGRect(x: 0, y: 700, width: 300, height: 300)) == 0)
    }

    @Test func aKeyboardOverTheBarLiftsItsBottomEdgeToTheKeyboardsTop() {
        // The floating keyboard of the Simulator, in the overlay's space (the overlay starts 127 points in).
        let keyboard = CGRect(x: 123, y: 711.5, width: 334, height: 335)
        let lift = TextBarKeyboard.lift(container: container, bar: bar, keyboard: keyboard)
        #expect(lift == 875 - 711.5)
        // The bar's bottom is then the keyboard's top, so nothing of the bar is under it.
        #expect(container.height - lift == keyboard.minY)
    }

    @Test func theBarEndsUpAtTheSamePlaceWhateverBandTheSystemLeavesAtTheBottom() {
        // The keyboard's place is the same in the screen; the overlay is taller where the system leaves no band.
        let keyboard = CGRect(x: 123, y: 711.5, width: 334, height: 335)
        let tall = CGSize(width: 580, height: 1190)
        let rise = TextBarKeyboard.lift(container: tall, bar: bar, keyboard: keyboard)
        #expect(tall.height - rise == keyboard.minY)
    }

    @Test func aKeyboardBesideAboveOrBelowTheBarMovesNothing() {
        // Beside it: the overlay is 580 wide.
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: CGRect(x: 600, y: 700, width: 300, height: 300)) == 0)
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: CGRect(x: -400, y: 700, width: 300, height: 300)) == 0)
        // Above it: the bar is the bottom 170 points of the overlay.
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: CGRect(x: 123, y: 100, width: 334, height: 335)) == 0)
        // Below it: under the overlay's bottom.
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: CGRect(x: 123, y: 875, width: 334, height: 300)) == 0)
    }

    @Test func aKeyboardOverOnlyTheBarsEdgeLiftsItJustClearOfIt() {
        // It covers the bar's top edge only, from above: the bar still rises to the keyboard's top.
        let keyboard = CGRect(x: 123, y: 600, width: 334, height: 120)
        let lift = TextBarKeyboard.lift(container: container, bar: bar, keyboard: keyboard)
        #expect(container.height - lift == keyboard.minY)
        // A keyboard that stops just above the bar leaves it alone.
        #expect(TextBarKeyboard.lift(container: container, bar: bar, keyboard: CGRect(x: 123, y: 500, width: 334, height: 200)) == 0)
    }

    @Test func aKeyboardWithNoRoomAboveItStopsTheBarAtTheTopOfTheOverlay() {
        let small = CGSize(width: 580, height: 400)
        let keyboard = CGRect(x: 0, y: 50, width: 580, height: 300)
        let lift = TextBarKeyboard.lift(container: small, bar: bar, keyboard: keyboard)
        #expect(lift == small.height - bar)
    }

    @Test func aBarTallerThanTheOverlayIsNeverLifted() {
        #expect(TextBarKeyboard.lift(container: CGSize(width: 580, height: 100), bar: 170, keyboard: CGRect(x: 0, y: 10, width: 580, height: 90)) == 0)
    }
}
