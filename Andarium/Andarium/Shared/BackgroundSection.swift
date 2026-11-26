// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// Home's Background section: what Android does when the person leaves
/// Andarium, as one row with a menu of the choices that work on this system
/// (`BackgroundModeOffer`), a row for the time limit while Keep running is
/// chosen, and a note under it for the choice in force. The section is drawn
/// only where there is a choice: on a device and an image that offer nothing
/// but Pause, Android pauses and the section is not there. The rows are the
/// session's Settings' as well (`BackgroundRows`), where the choice can change
/// while Android runs: a choice applies at the next leave.
struct BackgroundSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let guest = model.guest, model.backgroundOffer.isChoice {
            let inForce = model.backgroundOffer.effective(guest.background)
            HomeSection(title: BackgroundWords.sectionTitle) {
                BackgroundModeRow(inForce: inForce)
                if inForce == .keepRunning {
                    RowDivider()
                    BackgroundTimeLimitRow(minutes: guest.keepRunningMinutes)
                }
            } footer: {
                SectionNote(BackgroundWords.note(inForce))
            }
            .id("background")
        }
    }
}
