// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// What the notices over Android's screen are drawn on, and in. A notice's
/// words are read over a screen the person cannot choose, and glass shows
/// whatever Android draws behind it: over a light screen in dark mode the
/// heat notice's title measured 2.0:1 and its lines 2.4:1. A notice is
/// therefore an opaque card (the colour of the app's other cards, with no
/// glass under it) and the line under its title is a darker grey than the
/// system's secondary one. The network, graphics memory, heat, camera and
/// app opening notices and the failed-open banner share this, and so may any
/// notice that follows them (`View.noticeBacking`). Glass stays on the side
/// keys and the statistics capsule, which carry no sentence to read.
enum NoticeBacking {
    /// The corner radius of a notice that is a card; the capsule is a capsule.
    static let cornerRadius: CGFloat = 22

    /// The edge of the card: a hairline, and a thicker one while Increase
    /// Contrast is on, where the card's colour sits near the colour behind it.
    static let hairline: CGFloat = 0.5
    static let increasedContrastEdge: CGFloat = 1

    static func edgeWidth(contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? increasedContrastEdge : hairline
    }

    /// The soft shadow under the card's shape (not under its words).
    static let shadowOpacity: Double = 0.18
    static let shadowRadius: CGFloat = 6
    static let shadowOffset: CGFloat = 2

    /// The line under a title is the text colour at this share, which is the
    /// text message bar's second rank: the system's secondary colour measured
    /// 2.9-3.5:1 on a light card. Increase Contrast raises the share.
    static let secondaryShare: CGFloat = 0.62
    static let secondaryShareIncreasedContrast: CGFloat = 0.75

    static func bodyShare(contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? secondaryShareIncreasedContrast : secondaryShare
    }
}

private struct NoticeBackingModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background {
                // The shadow is the shape's alone: on the whole view it would
                // shade the words and the buttons too.
                shape.fill(Color(.secondarySystemGroupedBackground))
                    .shadow(
                        color: .black.opacity(NoticeBacking.shadowOpacity),
                        radius: NoticeBacking.shadowRadius, y: NoticeBacking.shadowOffset)
            }
            .overlay {
                shape.strokeBorder(Color(.separator), lineWidth: NoticeBacking.edgeWidth(contrast: contrast))
                    .allowsHitTesting(false)
            }
            // A touch on the card is the card's, not the guest's.
            .contentShape(shape)
    }
}

extension View {
    /// The backing of a notice over Android's screen: an opaque card with a
    /// hairline edge and a soft shadow.
    func noticeBacking() -> some View {
        modifier(NoticeBackingModifier(shape: .rect(cornerRadius: NoticeBacking.cornerRadius)))
    }

    /// The same backing in another shape (the capsule of a short notice).
    func noticeBacking(_ shape: some InsettableShape) -> some View {
        modifier(NoticeBackingModifier(shape: shape))
    }

    /// A notice's title: the text colour.
    func noticeTitleText() -> some View {
        font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
    }

    /// The line under a notice's title.
    func noticeBodyText() -> some View {
        modifier(NoticeBodyTextModifier())
    }
}

private struct NoticeBodyTextModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .font(.footnote)
            .foregroundStyle(Color(.label).opacity(NoticeBacking.bodyShare(contrast: contrast)))
    }
}
