// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore
import SwiftUI

/// Covers the guest while it is paused because the device is nearly out of
/// space: what is the matter, what to do, and the ways on. While it pauses
/// the guest the screen offers nothing; over a guest that holds still it
/// offers Resume, which reads the space again, and Shut down, which ends the
/// run the way leaving the guest does. Over a guest that did not hold still
/// it says so, and offers Shut down and Check again, never a resume.
struct SpacePauseOverlay: View {
    let pause: SpacePause
    let resume: () -> Void
    let shutDown: () -> Void
    let checkAgain: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
            Group {
                if #available(iOS 26.0, *) {
                    card.glassEffect(.regular, in: .rect(cornerRadius: 26))
                } else {
                    card.background(
                        .regularMaterial,
                        in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                    )
                }
            }
            .padding(24)
        }
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("spacePauseOverlay")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.orange)
                    .accessibilityHidden(true)
                Text(pause.title)
                    .font(.title3.weight(.bold))
            }
            Text(pause.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("spacePauseDetail")
            buttons
        }
        .padding(20)
        .frame(maxWidth: 380)
    }

    @ViewBuilder
    private var buttons: some View {
        if let working = pause.working {
            progress(
                working == .resuming ? "Resuming\u{2026}" : "Shutting down\u{2026}"
            )
        } else {
            switch pause.stage {
            case .pausing:
                progress("Pausing\u{2026}")
            case .paused:
                HStack(spacing: 10) {
                    Spacer()
                    Button("Shut down", action: shutDown)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("spacePauseShutDownButton")
                    Button("Resume", action: resume)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("spacePauseResumeButton")
                }
            case .notPaused:
                HStack(spacing: 10) {
                    Spacer()
                    Button("Check again", action: checkAgain)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("spacePauseCheckAgainButton")
                    Button("Shut down", action: shutDown)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("spacePauseShutDownButton")
                }
            }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text)
                .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
