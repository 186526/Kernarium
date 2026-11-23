// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Home's "Whole screen" on a folding iPhone (`SessionPlan`), for the cover
/// and the inner display alike, kept for the install across launches.
///
/// It is a stored value of its own, so it never rewrites the stored display
/// options (`DisplayOptions`).
public struct WholeScreenPreference {
    /// The stored value's key in the defaults database. It keeps the name from
    /// before the switch covered both displays, so an install keeps its value.
    public static let key = "andarium.wholeInnerDisplay"

    /// What a fresh install and an update that stored nothing start with: the
    /// one place the default is set. The model, the plan and the stored value
    /// all read it.
    public static let defaultIsOn = true

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The last value kept; `defaultIsOn` until one is.
    public var isOn: Bool { defaults.object(forKey: Self.key) as? Bool ?? Self.defaultIsOn }

    public func keep(_ on: Bool) {
        defaults.set(on, forKey: Self.key)
    }

    /// How a launch begins.
    public struct Launch: Equatable, Sendable {
        /// Whether the guest takes the whole screen from the start.
        public var isOn: Bool
        /// Whether what the person sets from here on is kept. A harness's
        /// launch decides for its run alone, so what the person chose stays.
        public var keepsChanges: Bool
    }

    /// The start of a launch. A launch that carries any launch setting is a
    /// harness's and starts with the default, so that a run does not inherit
    /// the person's choice; only a launch with none restores the kept value.
    public func launch(automated: Bool) -> Launch {
        automated
            ? Launch(isOn: Self.defaultIsOn, keepsChanges: false) : Launch(isOn: isOn, keepsChanges: true)
    }
}
