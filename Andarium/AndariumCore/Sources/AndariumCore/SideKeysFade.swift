// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What decides how much of the closed side keys shows: whether they have been
/// left alone (`idle`), Settings' "Side keys opacity when idle"
/// (`SideKeysPreference`) and the settings of the person's that keep the keys
/// whole. The view reads each from its environment and asks here.
public struct SideKeysFade: Equatable, Sendable {
    /// VoiceOver is on: it finds the keys by their place, whatever they draw.
    public var voiceOver: Bool
    /// Switch Control is on, which scans the keys as drawn.
    public var switchControl: Bool
    /// Reduce Transparency is on: the keys stay as solid as the system draws
    /// them.
    public var reduceTransparency: Bool
    /// Increase Contrast (darker system colours) is on.
    public var increasedContrast: Bool

    public init(
        voiceOver: Bool = false, switchControl: Bool = false, reduceTransparency: Bool = false,
        increasedContrast: Bool = false
    ) {
        self.voiceOver = voiceOver
        self.switchControl = switchControl
        self.reduceTransparency = reduceTransparency
        self.increasedContrast = increasedContrast
    }

    /// One of the settings keeps the keys fully opaque, idle or not.
    public var keepsKeysOpaque: Bool {
        voiceOver || switchControl || reduceTransparency || increasedContrast
    }

    /// How much of the closed keys shows: all of it unless they are idle and
    /// nothing keeps them whole, else `idleOpacity` within what the setting
    /// allows.
    public func opacity(idle: Bool, idleOpacity: Double) -> Double {
        guard idle, !keepsKeysOpaque else { return 1 }
        return SideKeysPreference.clampedIdleOpacity(idleOpacity)
    }
}
