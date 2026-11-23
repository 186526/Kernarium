// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct WholeScreenPreferenceTests {
    private func defaults() -> UserDefaults {
        let name = "WholeScreenPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aFreshInstallStartsOnTheDefault() {
        #expect(WholeScreenPreference(defaults: defaults()).isOn == WholeScreenPreference.defaultIsOn)
    }

    /// A value that is not a Boolean is no value: the default stands.
    @Test func aStoredValueThatIsNoBooleanLeavesTheDefault() {
        let store = defaults()
        store.set("yes", forKey: WholeScreenPreference.key)
        #expect(WholeScreenPreference(defaults: store).isOn == WholeScreenPreference.defaultIsOn)
    }

    /// A harness launch starts with the default and keeps nothing, whatever the person stored; the person's own
    /// launch restores the stored value and keeps what is set from there on.
    @Test(arguments: [true, false])
    func aHarnessLaunchStartsOnTheDefaultAndKeepsNothing(stored: Bool) {
        let store = defaults()
        WholeScreenPreference(defaults: store).keep(stored)
        let preference = WholeScreenPreference(defaults: store)
        #expect(
            preference.launch(automated: true)
                == WholeScreenPreference.Launch(isOn: WholeScreenPreference.defaultIsOn, keepsChanges: false))
        #expect(preference.launch(automated: false) == WholeScreenPreference.Launch(isOn: stored, keepsChanges: true))
        // Nothing the harness's launch asked was written.
        #expect(preference.isOn == stored)
    }

    @Test func aFreshInstallsOwnLaunchStartsOnTheDefaultAndKeepsWhatItSets() {
        let launch = WholeScreenPreference(defaults: defaults()).launch(automated: false)
        #expect(launch == WholeScreenPreference.Launch(isOn: WholeScreenPreference.defaultIsOn, keepsChanges: true))
    }

    @Test func whatThePersonSetsIsKept() {
        let store = defaults()
        WholeScreenPreference(defaults: store).keep(false)
        #expect(!WholeScreenPreference(defaults: store).isOn)
        WholeScreenPreference(defaults: store).keep(true)
        #expect(WholeScreenPreference(defaults: store).isOn)
    }
}
