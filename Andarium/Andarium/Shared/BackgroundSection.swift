// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// Home's Background section: what Android does when the person leaves
/// Andarium, as one row with a menu of the choices that work on this system
/// (`BackgroundModeOffer`), a row for the time limit while Keep running is
/// chosen, and a note under it for the choice in force. The section is drawn
/// only where there is a choice: on a device and an image that offer nothing
/// but Pause, Android pauses and the section is not there. Home is shown only
/// while no guest runs, so a choice applies at the next edge.
struct BackgroundSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let guest = model.guest, model.backgroundOffer.isChoice {
            let inForce = model.backgroundOffer.effective(guest.background)
            HomeSection(title: BackgroundWords.sectionTitle) {
                menuRow(inForce: inForce)
                if inForce == .keepRunning {
                    RowDivider()
                    timeLimitRow(guest.keepRunningMinutes)
                }
            } footer: {
                SectionNote(BackgroundWords.note(inForce))
            }
            .id("background")
        }
    }

    private func menuRow(inForce: BackgroundMode) -> some View {
        Menu {
            ForEach(model.backgroundOffer.modes, id: \.self) { mode in
                Toggle(isOn: Binding(
                    get: { inForce == mode },
                    set: { if $0 { model.setBackgroundMode(mode) } })
                ) {
                    Text(BackgroundWords.title(mode))
                    Text(BackgroundWords.subtitle(mode))
                }
            }
        } label: {
            // The choice in force is the line under the title, not a value at
            // the trailing edge: a name as long as "Keep media playing" does
            // not fit beside the title on an iPhone, and translations are
            // longer.
            HStack(spacing: 12) {
                IconTile(symbol: "moon.fill")
                VStack(alignment: .leading, spacing: 1) {
                    Text(BackgroundWords.rowTitle)
                        .foregroundStyle(.primary)
                    Text(BackgroundWords.title(inForce))
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 54)
            .contentShape(.rect)
        }
        .tint(Color.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(BackgroundWords.rowTitle))
        .accessibilityValue(Text(BackgroundWords.title(inForce)))
        .accessibilityIdentifier("home-background-menu")
    }

    /// Keep running's time: the length of the stay the person starts in
    /// Settings, with the choices in a menu, as the row above has.
    private func timeLimitRow(_ minutes: Int) -> some View {
        Menu {
            ForEach(KeepRunningLimit.choicesMinutes, id: \.self) { choice in
                Toggle(
                    BackgroundWords.timeLimit(minutes: choice),
                    isOn: Binding(
                        get: { minutes == choice },
                        set: { if $0 { model.setKeepRunningMinutes(choice) } }))
            }
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: "timer")
                VStack(alignment: .leading, spacing: 1) {
                    Text(BackgroundWords.timeLimitRow)
                        .foregroundStyle(.primary)
                    Text(BackgroundWords.timeLimit(minutes: minutes))
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 54)
            .contentShape(.rect)
        }
        .tint(Color.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(BackgroundWords.timeLimitRow))
        .accessibilityValue(Text(BackgroundWords.timeLimit(minutes: minutes)))
        .accessibilityIdentifier("home-background-time-limit")
    }
}
