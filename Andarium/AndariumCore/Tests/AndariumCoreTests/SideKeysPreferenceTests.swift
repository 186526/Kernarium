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

    /// A person's launch restores what was kept and keeps what they set next;
    /// a harness's starts opaque, whatever was kept, and keeps nothing.
    @Test func aHarnessLaunchStartsOpaqueAndKeepsNothing() {
        let store = defaults()
        let preference = SideKeysPreference(defaults: store)
        preference.keep(0.3)
        #expect(preference.launch(automated: false) == .init(idleOpacity: 0.3, keepsChanges: true))
        #expect(preference.launch(automated: true) == .init(idleOpacity: 1, keepsChanges: false))
        #expect(SideKeysPreference(defaults: defaults()).launch(automated: false).idleOpacity
            == SideKeysPreference.defaultIdleOpacity)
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
