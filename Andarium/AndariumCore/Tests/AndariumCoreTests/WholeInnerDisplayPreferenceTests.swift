// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct WholeInnerDisplayPreferenceTests {
    private func defaults() -> UserDefaults {
        let name = "WholeInnerDisplayPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aFreshInstallStartsOnTheDefault() {
        #expect(WholeInnerDisplayPreference(defaults: defaults()).isOn == WholeInnerDisplayPreference.defaultIsOn)
    }

    /// A value that is not a Boolean is no value: the default stands.
    @Test func aStoredValueThatIsNoBooleanLeavesTheDefault() {
        let store = defaults()
        store.set("yes", forKey: WholeInnerDisplayPreference.key)
        #expect(WholeInnerDisplayPreference(defaults: store).isOn == WholeInnerDisplayPreference.defaultIsOn)
    }

    @Test func whatThePersonSetsIsKept() {
        let store = defaults()
        WholeInnerDisplayPreference(defaults: store).keep(false)
        #expect(!WholeInnerDisplayPreference(defaults: store).isOn)
        WholeInnerDisplayPreference(defaults: store).keep(true)
        #expect(WholeInnerDisplayPreference(defaults: store).isOn)
    }
}
