// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the guest takes of the screen and what the session says, as pure functions of the option in force, the
/// release and what the boot's exchanges have come to (`EdgesLink`).
///
/// | Option in force | outcome none | told, covered | told, not covered | failed |
/// |---|---|---|---|---|
/// | Safe area | safe | safe | safe | safe |
/// | Extend to bottom (helper) | safe | bottom | bottom | bottom |
/// | Whole screen (helper, housing) | safe | whole | bottom | safe |
/// | Extend to bottom (no helper) | bottom from the start | | | |
///
/// A boot that was told the shape (`EdgesLink.Outcome.boot`) counts as told for the area, so the guest takes the
/// area from its first frame, and as none for the notice: nothing has failed.
///
/// Whole screen without a housing or without the helper is Extend to bottom (`ScreenArea.inForce`). The bottom area of a
/// window is its safe area (`bottomIsSafe`).
public enum EdgesAreaRule {
    /// How much of the screen the guest takes.
    public enum Area: Int, Equatable, Comparable, Sendable {
        /// The scene's safe area.
        case safe
        /// The safe area carried down to the bottom edge, the housing kept clear.
        case bottom
        /// Every edge, the housing included.
        case whole

        public static func < (lhs: Area, rhs: Area) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// The area for `option`, the option in force.
    /// - Parameters:
    ///   - helper: the release carries the helper, so Android is told what the guest takes.
    ///   - bottomIsSafe: the bottom area is the safe area (a window the system draws, Recovery).
    ///   - outcome: what the boot's exchanges have come to.
    ///   - covered: what Android holds covers what the scene needs now (`EdgesLink.covered(_:)`), which is false
    ///     while the scene needs nothing yet.
    public static func area(
        option: ScreenArea, helper: Bool, bottomIsSafe: Bool, outcome: EdgesLink.Outcome, covered: Bool
    ) -> Area {
        guard helper else { return option == .safeArea || bottomIsSafe ? .safe : .bottom }
        switch option {
        case .safeArea:
            return .safe
        case .bottom:
            // Strict boot: nothing beyond the safe area before the boot's first outcome, unless the boot was told.
            // After a failure the area stands, told nothing.
            return outcome == .none || bottomIsSafe ? .safe : .bottom
        case .whole:
            guard outcome == .told || outcome == .boot else { return .safe }
            return covered ? .whole : .bottom
        }
    }

    /// The notice the session shows: Android was not told what the guest takes, in the words of the option in
    /// force. Never under the safe area, without the helper, after an answer, or once it was dismissed; under
    /// Extend to bottom only where the area reaches below the safe area (`area`).
    public static func notice(
        option: ScreenArea, helper: Bool, outcome: EdgesLink.Outcome, area: Area, dismissed: Bool
    ) -> EdgesNotice.Kind? {
        guard helper, outcome == .failed, !dismissed else { return nil }
        switch option {
        case .safeArea: return nil
        case .bottom: return area == .bottom ? .partlyCovered : nil
        case .whole: return .keptToSafeArea
        }
    }
}
