// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// Every word of Home's Background section, in one place. The words are the
/// owner's to choose; these are the proposals.
enum BackgroundWords {
    static let sectionTitle: LocalizedStringKey = "Background"
    static let rowTitle = String(
        localized: "When you leave",
        comment: "The row of Home's Background section whose menu says what Android does when the person leaves Andarium. Its current choice is the line under it.")

    /// The name of a choice, in the row and in its menu. A mode that is not
    /// offered yet is in force as Pause (`BackgroundModeOffer.effective`).
    static func title(_ mode: BackgroundMode) -> String {
        guard mode == .media else {
            return String(
                localized: "Pause Android",
                comment: "A choice of Home's \"When you leave\": Android pauses while Andarium is out of the foreground.")
        }
        return String(
            localized: "Keep media playing",
            comment: "A choice of Home's \"When you leave\": Android keeps running while one of its apps plays music, a podcast or other media.")
    }

    /// The line under a choice in the menu.
    static func subtitle(_ mode: BackgroundMode) -> String {
        guard mode == .media else {
            return String(localized: "Everything pauses", comment: "The line under \"Pause Android\" in the \"When you leave\" menu.")
        }
        return String(localized: "Music and podcasts go on", comment: "The line under \"Keep media playing\" in the \"When you leave\" menu.")
    }

    /// What the choice in force does, under the section.
    static func note(_ mode: BackgroundMode) -> String {
        guard mode == .media else {
            return String(
                localized: "Android pauses when you leave Andarium and carries on when you return.",
                comment: "The note under Home's Background section while Pause Android is chosen.")
        }
        return String(
            localized:
                "When an Android app is playing music, a podcast or other media, it keeps playing after you leave, with its controls on the Lock Screen and in Control Center. Games and other apps pause.",
            comment: "The note under Home's Background section while Keep media playing is chosen.")
    }

    static func symbol(_ mode: BackgroundMode) -> String {
        mode == .media ? "music.note" : "pause.fill"
    }
}

/// Home's Background section: what Android does when the person leaves
/// Andarium, as one row with a menu of the choices that work on this system
/// (`BackgroundModeOffer`) and a note under it for the choice in force. The
/// section is drawn only where there is a choice: on an image that cannot pass
/// Android's media through, Android pauses and the section is not there. Home
/// is shown only while no guest runs, so a choice applies at the next edge.
struct BackgroundSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let guest = model.guest, model.backgroundOffer.isChoice {
            let inForce = model.backgroundOffer.effective(guest.background)
            HomeSection(title: BackgroundWords.sectionTitle) {
                menuRow(inForce: inForce)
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
}
