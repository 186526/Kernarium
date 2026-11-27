// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

// Home's JIT status, the row of the Performance section where the JIT switch
// was. This file is self-contained: it needs only HomeGroup and
// InfoSheet.projectURL, and the words in the `JIT` table. `JitStatus.State`
// maps to one `JitStatusLook` (`JitStatus.look`).

/// One state of Home's JIT status: everything the row draws.
struct JitStatusLook: Equatable, Sendable {
    /// How the state reads at a glance: the colour of the tile.
    enum Tone: Equatable, Sendable {
        /// The next start runs on the JIT.
        case on
        /// The next start runs without it; nothing went wrong.
        case off
        /// The next start runs without it, and something is to be done.
        case attention
        /// Under way, for a few seconds.
        case working
    }

    /// The mark on the tile; a spinner takes its place while `working`.
    let symbol: String
    let tone: Tone
    /// The state, in a few words.
    let title: String
    /// The one thing to do, as one short sentence under the title.
    var step: String?
    /// The row opens the JIT page of the project's wiki.
    var opensGuide = false
}

extension JitStatusLook {
    static let onTitle = String(
        localized: "JIT is on", table: "JIT",
        comment: "Home's JIT status: the next start runs on JIT. JIT is a name and stays as it is.")
    static let offTitle = String(
        localized: "JIT is off", table: "JIT",
        comment: "Home's JIT status: the next start runs without JIT. JIT is a name and stays as it is.")

    /// Not opened from StikDebug (or StikDebug left before it answered):
    /// the common case.
    static let off = JitStatusLook(
        symbol: "bolt.slash.fill", tone: .off, title: offTitle,
        step: String(
            localized: "To use JIT, open Andarium from StikDebug.", table: "JIT",
            comment: "Under JIT is off on Home: no debugger is attached. Opening Andarium from StikDebug works whether or not Andarium is already open. JIT and StikDebug are names and stay as they are."),
        opensGuide: true)

    /// StikDebug is preparing the memory; it takes a few seconds.
    static let preparing = JitStatusLook(
        symbol: "bolt.fill", tone: .working,
        title: String(
            localized: "Preparing JIT", table: "JIT",
            comment: "Home's JIT status, and the detail of the system step on the boot screen, while StikDebug prepares JIT. JIT is a name and stays as it is."))

    /// Prepared for this virtual machine: the next start runs on the JIT.
    /// It stays so when StikDebug goes away.
    static let active = JitStatusLook(symbol: "bolt.fill", tone: .on, title: onTitle)

    /// Prepared, but the CPU or memory changed since in a way it no longer
    /// fits; this process cannot prepare again.
    static let needsReopen = JitStatusLook(
        symbol: "exclamationmark.triangle.fill", tone: .attention, title: offTitle,
        step: String(
            localized: "The CPU or memory changed. Close Andarium, then open it from StikDebug.", table: "JIT",
            comment: "Under JIT is off on Home: the virtual machine's CPU or memory changed after JIT was prepared, and only a new Andarium process can prepare it again. JIT and StikDebug are names and stay as they are."),
        opensGuide: true)

    /// The debugger answered but the memory could not be prepared, or it is
    /// not the script that serves Andarium; this process cannot try again.
    static let failed = JitStatusLook(
        symbol: "exclamationmark.triangle.fill", tone: .attention, title: offTitle,
        step: String(
            localized: "Close Andarium, then open it from StikDebug with the universal script.", table: "JIT",
            comment: "Under JIT is off on Home: a debugger was attached but JIT could not be prepared. StikDebug is another project's name, and \"universal script\" is the name StikDebug gives its script: keep both in English in every language."),
        opensGuide: true)

    /// The JIT page of the project's wiki, opened as the sideloading page is.
    static let guidePage = "wiki/JIT"
    static let guideURL = InfoSheet.projectURL.appending(path: guidePage)
    static let guideHint = String(
        localized: "Opens the JIT notes on GitHub.", table: "JIT",
        comment: "VoiceOver hint of Home's JIT status while JIT is off: the row opens the project's wiki page about JIT. JIT and GitHub are names.")

    /// What VoiceOver says for the row: the state, then the step.
    var spoken: String {
        guard let step else { return title }
        return "\(title), \(step)"
    }
}

/// The tile: the state's mark on its colour, or a spinner while preparing.
struct JitStatusTile: View {
    let look: JitStatusLook

    var body: some View {
        ZStack {
            if look.tone == .working {
                ProgressView().controlSize(.small).tint(.white)
            } else {
                Image(systemName: look.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 30, height: 30)
        .background(color.gradient, in: .rect(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    private var color: Color {
        switch look.tone {
        case .on: .green
        case .off: .gray
        case .attention: .orange
        case .working: .accentColor
        }
    }
}

/// Home's JIT status: the tile, the state, and under it the one step, which
/// wraps freely. A row with a step opens the JIT page: the whole row is the
/// target, with the info mark at its trailing edge as a list cell's accessory,
/// and VoiceOver reads it as one link. A row without one is plain text.
struct JitStatusRow: View {
    @Environment(\.openURL) private var openURL
    let look: JitStatusLook

    var body: some View {
        if look.opensGuide {
            Button { openURL(JitStatusLook.guideURL) } label: { content }
                .buttonStyle(PressedRowStyle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(look.spoken)
                .accessibilityHint(JitStatusLook.guideHint)
                .accessibilityRemoveTraits(.isButton)
                .accessibilityAddTraits(.isLink)
                .accessibilityIdentifier("home-jit-status")
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(look.spoken)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("home-jit-status")
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            JitStatusTile(look: look)
            VStack(alignment: .leading, spacing: 2) {
                Text(look.title)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let step = look.step {
                    Text(step)
                        .font(.footnote)
                        .foregroundStyle(look.opensGuide ? Color.accentColor : .secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if look.opensGuide {
                Image(systemName: "info.circle")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, look.step == nil ? 0 : 10)
        .frame(minHeight: 54)
        .contentShape(.rect)
    }

    /// A list cell's press: the row darkens while it is held.
    private struct PressedRowStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(configuration.isPressed ? Color(.systemFill) : .clear, in: .rect(cornerRadius: 26))
        }
    }
}

/// The JIT group of Home's Performance section: the row in its own panel,
/// with nothing beneath it.
struct JitStatusGroup: View {
    let look: JitStatusLook

    var body: some View {
        HomeGroup { JitStatusRow(look: look) } footer: { EmptyView() }
    }
}
