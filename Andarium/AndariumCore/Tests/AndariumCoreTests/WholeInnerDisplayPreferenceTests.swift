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

    /// A harness launch starts with the default and keeps nothing, whatever the person stored; the person's own
    /// launch restores the stored value and keeps what is set from there on.
    @Test(arguments: [true, false])
    func aHarnessLaunchStartsOnTheDefaultAndKeepsNothing(stored: Bool) {
        let store = defaults()
        WholeInnerDisplayPreference(defaults: store).keep(stored)
        let preference = WholeInnerDisplayPreference(defaults: store)
        #expect(
            preference.launch(automated: true)
                == WholeInnerDisplayPreference.Launch(isOn: WholeInnerDisplayPreference.defaultIsOn, keepsChanges: false))
        #expect(preference.launch(automated: false) == WholeInnerDisplayPreference.Launch(isOn: stored, keepsChanges: true))
        // Nothing the harness's launch asked was written.
        #expect(preference.isOn == stored)
    }

    @Test func aFreshInstallsOwnLaunchStartsOnTheDefaultAndKeepsWhatItSets() {
        let launch = WholeInnerDisplayPreference(defaults: defaults()).launch(automated: false)
        #expect(launch == WholeInnerDisplayPreference.Launch(isOn: WholeInnerDisplayPreference.defaultIsOn, keepsChanges: true))
    }

    @Test func whatThePersonSetsIsKept() {
        let store = defaults()
        WholeInnerDisplayPreference(defaults: store).keep(false)
        #expect(!WholeInnerDisplayPreference(defaults: store).isOn)
        WholeInnerDisplayPreference(defaults: store).keep(true)
        #expect(WholeInnerDisplayPreference(defaults: store).isOn)
    }
}
