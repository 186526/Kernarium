// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What Core Bluetooth's `CBManager.authorization` says, which never asks.
public enum BluetoothAuthorization: Equatable, Sendable {
    case notDetermined, restricted, denied, allowedAlways
}

/// Whether a start asks the runtime for the Bluetooth host feature: the person's switch is on, iOS allows it, the
/// Android release this copy carries offers it, the build has it, and this is a device (the Simulator has no radio).
public enum BluetoothStart {
    public static func requested(
        switchOn: Bool, authorization: BluetoothAuthorization, releaseOffers: Bool, compiledIn: Bool, simulator: Bool
    ) -> Bool {
        switchOn && authorization == .allowedAlways && releaseOffers && compiledIn && !simulator
    }
}
