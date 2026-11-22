// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Settings' "Use the whole inner screen" on a folding iPhone (`SessionPlan`),
/// kept for the install across launches.
///
/// It is a stored value of its own, so it never rewrites the stored display
/// options (`DisplayOptions`).
public struct WholeInnerDisplayPreference {
    /// The stored value's key in the defaults database.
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
}
