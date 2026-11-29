// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Whether this launch offers the two background modes that keep Android
/// running behind the screen: Keep media playing (`BackgroundMode.media`) and
/// Picture in Picture (`BackgroundMode.pictureInPicture`). Off, the only mode
/// is Pause everywhere (`BackgroundModeOffer`): nothing names the others, and
/// a guest's stored choice is neither read into behaviour nor changed. The
/// modes exist behind this value for testing; a person who starts the
/// application from the Home screen cannot turn it on, and every shipped build
/// is off.
public struct BackgroundModeAvailability: Equatable, Sendable {
    public var isOn: Bool

    public static let off = BackgroundModeAvailability(isOn: false)
    public static let on = BackgroundModeAvailability(isOn: true)

    public init(isOn: Bool) {
        self.isOn = isOn
    }

    /// The value a harness launch states (the application's launch setting,
    /// `ANDARIUM_BACKGROUND_MODES`): "on" is on, and no value or any other
    /// value is off.
    public init(launchValue: String?) {
        self.init(isOn: launchValue == "on")
    }
}
