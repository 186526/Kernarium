// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// The words of Home's AOT row.
enum TranslatedLibrariesWords {
    /// The row's title. AOT is a name and stays as it is, as JIT does; the note
    /// says what it is.
    static let title = "AOT"

    /// The line beneath the group while the switch works: that the libraries
    /// run faster, and when to turn it off.
    static let note = String(
        localized: "Translated system libraries run faster. Turn off only to troubleshoot.",
        comment: "The note beneath the AOT group on Home, in the footer style. AOT is a name and stays as it is. Says that the translated system libraries (Android's own libraries, run from machine code translated ahead of time) make Android faster, and that the switch is only for trouble-shooting.")
}

/// Whether Android's system libraries run from the code translated from them
/// ahead of time (`AppModel.translatedLibrariesOn`), the second group of Home's
/// Performance section, between "120 Hz" and JIT. It is drawn only in a build
/// that carries the translated-code framework, and applies when Android next
/// starts: Home shows only while no guest runs. The cell is the icon, the title
/// and the switch; the note is beneath the group (`TranslatedLibrariesNote`).
/// The row works the same whichever engine the next start runs on: the gadget
/// engine and the JIT both run the translated code.
struct TranslatedLibrariesRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let title = TranslatedLibrariesWords.title
        let spoken: String = "\(title), \(TranslatedLibrariesWords.note)"
        OptionRow(title: title, symbol: "books.vertical.fill") {
            Toggle(isOn: Binding(
                get: { model.translatedLibrariesOn },
                set: { model.setTranslatedLibraries($0) }
            )) { Text(verbatim: title) }
            .labelsHidden()
            .accessibilityIdentifier("home-aot-switch")
        }
        // VoiceOver says the name first and then the note beneath the group, as a
        // label, so that it is heard with hints off; the switch's own state
        // follows. The label is a String, so that no catalog key is extracted
        // from it.
        .accessibilityLabel(spoken)
        // Voice Control matches the name alone, as it is on the screen.
        .accessibilityInputLabels([title])
        .id("aot")
    }
}

/// The line beneath the AOT group. The row says it for VoiceOver, so this is
/// not read again.
struct TranslatedLibrariesNote: View {
    var body: some View {
        SpokenNote(TranslatedLibrariesWords.note)
    }
}
