// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// Every word of Home's Background section, of the session Settings' Keep Running
/// button and of iOS's progress card while Android keeps running, in one place.
/// The words are the owner's to choose; these are the proposals.
enum BackgroundWords {
    static let sectionTitle: LocalizedStringKey = "Background"
    static let rowTitle = String(
        localized: "When you leave",
        comment: "The row of Home's Background section whose menu says what Android does when the person leaves Andarium. Its current choice is the line under it.")

    /// The name of a choice, in the row and in its menu. A mode that is not
    /// offered is in force as Pause (`BackgroundModeOffer.effective`).
    static func title(_ mode: BackgroundMode) -> String {
        switch mode {
        case .pause:
            return String(
                localized: "Pause Android",
                comment: "A choice of Home's \"When you leave\": Android pauses while Andarium is out of the foreground.")
        case .media:
            return String(
                localized: "Keep media playing",
                comment: "A choice of Home's \"When you leave\": Android keeps running while one of its apps plays music, a podcast or other media.")
        case .pictureInPicture:
            return String(
                localized: "Picture in Picture",
                comment: "A choice of Home's \"When you leave\": Android keeps running in a small window over the person's other apps. iOS's own name for the feature.")
        case .keepRunning:
            return String(
                localized: "Keep running",
                comment: "A choice of Home's \"When you leave\": Android keeps running with its screen off for a time the person chooses.")
        }
    }

    /// The line under a choice in the menu.
    static func subtitle(_ mode: BackgroundMode) -> String {
        switch mode {
        case .pause:
            return String(localized: "Everything pauses", comment: "The line under \"Pause Android\" in the \"When you leave\" menu.")
        case .media:
            return String(localized: "Music and podcasts go on", comment: "The line under \"Keep media playing\" in the \"When you leave\" menu.")
        case .pictureInPicture:
            return String(
                localized: "Android stays in a small window",
                comment: "The line under \"Picture in Picture\" in the \"When you leave\" menu.")
        case .keepRunning:
            return String(
                localized: "For a time you choose, screen off",
                comment: "The line under \"Keep running\" in the \"When you leave\" menu.")
        }
    }

    /// What the choice in force does, under the section.
    static func note(_ mode: BackgroundMode) -> String {
        switch mode {
        case .pause:
            return String(
                localized: "Android pauses when you leave Andarium and carries on when you return.",
                comment: "The note under Home's Background section while Pause Android is chosen.")
        case .media:
            return String(
                localized:
                    "When an Android app is playing music, a podcast or other media, it keeps playing after you leave, with its controls on the Lock Screen and in Control Center. Games and other apps pause.",
                comment: "The note under Home's Background section while Keep media playing is chosen.")
        case .pictureInPicture:
            return String(
                localized:
                    "Android keeps running in a small window over your other apps. It uses as much battery as it does in front. Close the window to pause it.",
                comment: "The note under Home's Background section while Picture in Picture is chosen.")
        case .keepRunning:
            return String(
                localized:
                    "Before you leave, tap Keep Running in Settings. Android keeps working with its screen off until the time is up. iOS shows how long is left; you can stop it there, and iOS may end it early.",
                comment: "The note under Home's Background section while Keep running is chosen. Keep Running is the button in the session's Settings.")
        }
    }

    static func symbol(_ mode: BackgroundMode) -> String {
        switch mode {
        case .pause: "pause.fill"
        case .media: "music.note"
        case .pictureInPicture: "pip.fill"
        case .keepRunning: "timer"
        }
    }

    // MARK: Keep running

    static let timeLimitRow = String(
        localized: "Time limit",
        comment: "The row under \"When you leave\" while Keep running is chosen: how long Android keeps running once the person starts it. Its current value is the line under it.")

    /// A time limit as the system writes a length of time in the person's
    /// language: "15 minutes", "1 hour".
    static func timeLimit(minutes: Int) -> String {
        Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    static let startKeepingRunning = String(
        localized: "Keep Running",
        comment: "The button in the session's Settings, shown while Keep running is chosen, that starts the time during which Android keeps running after the person leaves.")
    static let stopKeepingRunning = String(
        localized: "Stop Keeping Running",
        comment: "The button in the session's Settings that ends the time during which Android keeps running after the person leaves.")

    /// What iOS's progress card says while Keep running is on: the title, the
    /// time left (and, before iOS starts the task, the whole time) and the
    /// end.
    static let jobTitle = String(
        localized: "Android keeps running",
        comment: "The title of iOS's progress card while Android keeps running after the person left Andarium.")
    static func jobMinutesLeft(_ minutes: Int) -> String {
        String(
            localized: "\(minutes) minutes left",
            comment: "The line under the title of iOS's progress card while Android keeps running: the whole minutes until the time is up (at least one).")
    }
    static let jobFinishing = String(
        localized: "Finishing",
        comment: "The line under the title of iOS's progress card once the time is up.")
}
