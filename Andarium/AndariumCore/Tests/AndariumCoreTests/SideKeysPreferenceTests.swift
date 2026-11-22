// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct SideKeysPreferenceTests {
    private func defaults() -> UserDefaults {
        let name = "SideKeysPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// The default is one constant: a fresh install and an update read it until
    /// the person sets a value, and it is fully opaque, so the keys do not fade.
    @Test func theDefaultLeavesTheClosedKeysOpaque() {
        #expect(SideKeysPreference.defaultIdleOpacity == 1)
        #expect(SideKeysPreference.minimumIdleOpacity ... 1 ~= SideKeysPreference.defaultIdleOpacity)
        #expect(SideKeysPreference(defaults: defaults()).idleOpacity == SideKeysPreference.defaultIdleOpacity)
    }

    @Test func whatThePersonSetsIsKept() {
        let store = defaults()
        SideKeysPreference(defaults: store).keep(0.4)
        #expect(SideKeysPreference(defaults: store).idleOpacity == 0.4)
    }

    /// The floor is one constant: the faintest a value goes, kept or stored.
    @Test func theFloorIsOutOfSightAndNothingGoesAboveOpaque() {
        #expect(SideKeysPreference.minimumIdleOpacity == 0)
        let floor = SideKeysPreference.minimumIdleOpacity
        let store = defaults()
        let preference = SideKeysPreference(defaults: store)
        preference.keep(floor)
        #expect(preference.idleOpacity == floor)
        preference.keep(floor - 1)
        #expect(preference.idleOpacity == floor)
        preference.keep(3)
        #expect(preference.idleOpacity == 1)
        #expect(SideKeysPreference.clampedIdleOpacity(.nan) == 1)
        store.set(floor - 0.5, forKey: SideKeysPreference.key)
        #expect(preference.idleOpacity == floor)
    }
}
