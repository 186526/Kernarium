// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// How long a Keep running stay lasts: the time the person chose on Home for
/// the guest, which the continued task iOS runs for the stay is given.
public enum KeepRunningLimit {
    /// The times Home offers, in minutes.
    public static let choicesMinutes = [15, 30, 60, 120]
    /// The time of a guest that has not chosen one, and of one stored before
    /// the choice existed.
    public static let defaultMinutes = 30

    /// The limit a stored value stands for: itself where it is one of the
    /// choices, else the default, so that a value this version does not offer
    /// never reaches a stay.
    public static func resolved(_ minutes: Int?) -> Int {
        guard let minutes, choicesMinutes.contains(minutes) else { return defaultMinutes }
        return minutes
    }
}

/// What the device lets Andarium keep running when the person leaves it: the
/// Picture in Picture window, and the continued task that Keep running is. Each
/// is offered only where it works, so that a device without it shows the choices
/// that it has.
public struct BackgroundSupport: Equatable, Sendable {
    public var pictureInPicture: Bool
    public var keepRunning: Bool

    public init(pictureInPicture: Bool, keepRunning: Bool) {
        self.pictureInPicture = pictureInPicture
        self.keepRunning = keepRunning
    }

    /// Neither: what a device that offers nothing here, or a test that does
    /// not care, has.
    public static let none = BackgroundSupport(pictureInPicture: false, keepRunning: false)
    /// Both: an iPhone or iPad whose system shows the window.
    public static let all = BackgroundSupport(pictureInPicture: true, keepRunning: true)

    /// The rule. The window is offered where the system says it can show one
    /// (`AVPictureInPictureController.isPictureInPictureSupported()`). The
    /// continued task is an iOS and iPadOS facility, and an iPad app on a Mac
    /// is not suspended in the background to need one, so a Mac is not offered
    /// it.
    public static func of(pictureInPictureSupported: Bool, onMac: Bool) -> BackgroundSupport {
        BackgroundSupport(pictureInPicture: pictureInPictureSupported, keepRunning: !onMac)
    }
}

/// Whether the Picture in Picture window can show, as the system says at an
/// edge.
public enum BackgroundWindowState: Equatable, Sendable {
    /// There is no window to show: the guest did not choose it, the system
    /// cannot show one, or the layer is not on screen.
    case none
    /// iOS will show the window as the application leaves.
    case possible
    /// The window is on screen already.
    case active
}

/// Where Keep running's continued task stands, for the button in Settings.
public enum KeepRunningState: Equatable, Sendable {
    /// No task: the button starts one.
    case idle
    /// Asked of iOS, which has not started it.
    case waiting
    /// iOS runs it.
    case running

    /// Whether the button stops the stay rather than starts one.
    public var isOn: Bool { self != .idle }

    /// Whether the stay ends when the choice in force becomes `mode`: a stay
    /// that is waiting or running belongs to Keep running, and any other choice
    /// ends it exactly as the button's Stop does (a request iOS has not started
    /// is withdrawn, a task that runs is ended).
    public func endsWhenChoiceBecomes(_ mode: BackgroundMode) -> Bool {
        isOn && mode != .keepRunning
    }
}
