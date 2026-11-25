// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct ScreenAreaPreferenceTests {
    private func defaults() -> UserDefaults {
        let name = "ScreenAreaPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theKeyAndTheDefaultAreTheNamedConstants() {
        #expect(ScreenAreaPreference.key == "andarium.screenArea")
        #expect(ScreenAreaPreference.legacyKey == "andarium.wholeInnerDisplay")
        #expect(ScreenAreaPreference.defaultArea == .bottom)
        #expect(ScreenArea.allCases.map(\.rawValue) == ["safeArea", "bottom", "whole"])
    }

    @Test func aFreshInstallStartsOnTheDefault() {
        #expect(ScreenAreaPreference(defaults: defaults()).area == ScreenAreaPreference.defaultArea)
    }

    /// A value that is none of the three is no value: the default stands, and nothing is rewritten.
    @Test(arguments: ["yes", "", "Whole", "3"])
    func aStoredValueThatIsNoAreaLeavesTheDefault(stored: String) {
        let store = defaults()
        store.set(stored, forKey: ScreenAreaPreference.key)
        #expect(ScreenAreaPreference(defaults: store).area == ScreenAreaPreference.defaultArea)
        #expect(store.string(forKey: ScreenAreaPreference.key) == stored)
    }

    @Test func aValueThatIsNoStringLeavesTheDefault() {
        let store = defaults()
        store.set(true, forKey: ScreenAreaPreference.key)
        #expect(ScreenAreaPreference(defaults: store).area == ScreenAreaPreference.defaultArea)
    }

    @Test(arguments: ScreenArea.allCases)
    func whatThePersonSetsIsKept(area: ScreenArea) {
        let store = defaults()
        ScreenAreaPreference(defaults: store).keep(area)
        #expect(ScreenAreaPreference(defaults: store).area == area)
        #expect(store.string(forKey: ScreenAreaPreference.key) == area.rawValue)
    }

    // MARK: Migration

    /// An install of release 1.1 stored nothing; one that had the unreleased switch off stores `safeArea`, one
    /// that had it on, or never stored, stores nothing. The earlier key is gone in every case.
    @Test func theMigrationTable() {
        // earlier switch, stored value, the value the launch starts with, what stays stored
        let table: [(Bool?, ScreenArea?, ScreenArea, ScreenArea?)] = [
            (nil, nil, .bottom, nil),
            (true, nil, .bottom, nil),
            (false, nil, .safeArea, .safeArea),
            // The new key wins over the old one wherever both exist.
            (false, .whole, .whole, .whole),
            (true, .safeArea, .safeArea, .safeArea),
            (nil, .whole, .whole, .whole),
        ]
        for (legacy, stored, expected, kept) in table {
            let store = defaults()
            if let legacy { store.set(legacy, forKey: ScreenAreaPreference.legacyKey) }
            if let stored { store.set(stored.rawValue, forKey: ScreenAreaPreference.key) }
            let launch = ScreenAreaPreference(defaults: store).launch(automated: false)
            let row = "\(String(describing: legacy)) \(String(describing: stored))"
            #expect(launch == ScreenAreaPreference.Launch(area: expected, keepsChanges: true), "\(row)")
            #expect(store.object(forKey: ScreenAreaPreference.legacyKey) == nil, "\(row)")
            #expect(store.string(forKey: ScreenAreaPreference.key) == kept?.rawValue, "\(row)")
        }
    }

    /// The earlier key's value is a Boolean; anything else is no switch and writes nothing, but the key goes.
    @Test func anEarlierValueThatIsNoBooleanStoresNothing() {
        let store = defaults()
        store.set("off", forKey: ScreenAreaPreference.legacyKey)
        #expect(ScreenAreaPreference(defaults: store).launch(automated: false).area == .bottom)
        #expect(store.object(forKey: ScreenAreaPreference.legacyKey) == nil)
        #expect(store.object(forKey: ScreenAreaPreference.key) == nil)
    }

    @Test func theMigrationRunsOnceAndAllowsALaterChoice() {
        let store = defaults()
        store.set(false, forKey: ScreenAreaPreference.legacyKey)
        let preference = ScreenAreaPreference(defaults: store)
        #expect(preference.launch(automated: false).area == .safeArea)
        preference.keep(.bottom)
        #expect(preference.launch(automated: false).area == .bottom)
        #expect(store.object(forKey: ScreenAreaPreference.legacyKey) == nil)
    }

    // MARK: Launch

    /// A harness launch starts with the default and keeps nothing, whatever the person stored; the person's own
    /// launch restores the stored value and keeps what is set from there on.
    @Test(arguments: ScreenArea.allCases)
    func aHarnessLaunchStartsOnTheDefaultAndKeepsNothing(stored: ScreenArea) {
        let store = defaults()
        ScreenAreaPreference(defaults: store).keep(stored)
        let preference = ScreenAreaPreference(defaults: store)
        #expect(
            preference.launch(automated: true)
                == ScreenAreaPreference.Launch(area: ScreenAreaPreference.defaultArea, keepsChanges: false))
        #expect(preference.launch(automated: false) == ScreenAreaPreference.Launch(area: stored, keepsChanges: true))
        // Nothing the harness's launch asked was written.
        #expect(preference.area == stored)
    }

    /// A harness launch touches nothing: an earlier install's switch stays until the person's own launch.
    @Test func aHarnessLaunchLeavesTheEarlierSwitchAlone() {
        let store = defaults()
        store.set(false, forKey: ScreenAreaPreference.legacyKey)
        let launch = ScreenAreaPreference(defaults: store).launch(automated: true)
        #expect(launch == ScreenAreaPreference.Launch(area: .bottom, keepsChanges: false))
        #expect(store.object(forKey: ScreenAreaPreference.legacyKey) as? Bool == false)
        #expect(store.object(forKey: ScreenAreaPreference.key) == nil)
    }

    @Test func aFreshInstallsOwnLaunchStartsOnTheDefaultAndKeepsWhatItSets() {
        let launch = ScreenAreaPreference(defaults: defaults()).launch(automated: false)
        #expect(launch == ScreenAreaPreference.Launch(area: ScreenAreaPreference.defaultArea, keepsChanges: true))
    }

    // MARK: The option in force

    /// Each stored value, on each display, on each release: option 1 for `safeArea` and option 2 for `bottom`
    /// everywhere; `whole` is option 3 only where a housing is told, with the helper to tell it.
    @Test func theOptionInForceForEveryValueDisplayAndRelease() {
        let table: [(ScreenArea, ScreenAreaDisplay, Bool, ScreenArea)] = [
            (.safeArea, .withHousing, true, .safeArea), (.safeArea, .withHousing, false, .safeArea),
            (.safeArea, .withoutHousing, true, .safeArea), (.safeArea, .withoutHousing, false, .safeArea),
            (.bottom, .withHousing, true, .bottom), (.bottom, .withHousing, false, .bottom),
            (.bottom, .withoutHousing, true, .bottom), (.bottom, .withoutHousing, false, .bottom),
            (.whole, .withHousing, true, .whole), (.whole, .withHousing, false, .bottom),
            (.whole, .withoutHousing, true, .bottom), (.whole, .withoutHousing, false, .bottom),
        ]
        #expect(table.count == ScreenArea.allCases.count * 2 * 2)
        for (stored, display, helper, expected) in table {
            #expect(
                stored.inForce(on: display, releaseHasHelper: helper) == expected,
                "\(stored) on \(display), helper \(helper)")
        }
    }

    @Test func aDisplayWithoutAHousingNeverRunsOptionThree() {
        for stored in ScreenArea.allCases {
            for helper in [true, false] {
                #expect(stored.inForce(on: .withoutHousing, releaseHasHelper: helper) != .whole)
            }
        }
    }

    // MARK: The choices

    @Test func aHousingListsThreeChoicesAndNoneListsTwo() {
        #expect(ScreenArea.choices(on: .withHousing) == [.safeArea, .bottom, .whole])
        #expect(ScreenArea.choices(on: .withoutHousing) == [.safeArea, .whole])
    }

    /// The ticked row is always one of the listed ones, whatever is stored.
    @Test func theTickedRowIsAlwaysListed() {
        for stored in ScreenArea.allCases {
            for display in [ScreenAreaDisplay.withHousing, .withoutHousing] {
                for helper in [true, false] {
                    #expect(ScreenArea.choices(on: display).contains(stored.ticked(on: display, releaseHasHelper: helper)))
                }
            }
        }
    }

    @Test func theTickedRowOnADisplayWithAHousingIsTheOptionInForce() {
        // whole on a release without the helper ticks Extend to bottom, the choice in force.
        #expect(ScreenArea.whole.ticked(on: .withHousing, releaseHasHelper: false) == .bottom)
        #expect(ScreenArea.whole.ticked(on: .withHousing, releaseHasHelper: true) == .whole)
        #expect(ScreenArea.bottom.ticked(on: .withHousing, releaseHasHelper: true) == .bottom)
        #expect(ScreenArea.safeArea.ticked(on: .withHousing, releaseHasHelper: false) == .safeArea)
    }

    /// Without a housing a stored `bottom`, or a `whole`, is shown as the whole screen ticked; only a safe area
    /// is shown as one.
    @Test func theTickedRowWithoutAHousingIsTheSafeAreaOrTheWholeScreen() {
        for helper in [true, false] {
            #expect(ScreenArea.safeArea.ticked(on: .withoutHousing, releaseHasHelper: helper) == .safeArea)
            #expect(ScreenArea.bottom.ticked(on: .withoutHousing, releaseHasHelper: helper) == .whole)
            #expect(ScreenArea.whole.ticked(on: .withoutHousing, releaseHasHelper: helper) == .whole)
        }
    }

    @Test func theWholeScreenOfADisplayWithAHousingNeedsTheHelper() {
        #expect(!ScreenArea.isAvailable(.whole, on: .withHousing, releaseHasHelper: false))
        #expect(ScreenArea.isAvailable(.whole, on: .withHousing, releaseHasHelper: true))
        #expect(ScreenArea.isAvailable(.whole, on: .withoutHousing, releaseHasHelper: false))
        #expect(ScreenArea.isAvailable(.bottom, on: .withHousing, releaseHasHelper: false))
        #expect(ScreenArea.isAvailable(.safeArea, on: .withHousing, releaseHasHelper: false))
    }

    // MARK: Saving

    /// Saving writes the row picked, and only when it is not the row ticked when the sheet opened: a value a
    /// display only projects is never rewritten by saving with the tick unchanged.
    @Test func savingWritesOnlyAChangedTick() {
        #expect(ScreenArea.stored(picked: .whole, opened: .whole) == nil)
        #expect(ScreenArea.stored(picked: .safeArea, opened: .safeArea) == nil)
        #expect(ScreenArea.stored(picked: .bottom, opened: .bottom) == nil)
        #expect(ScreenArea.stored(picked: .whole, opened: .safeArea) == .whole)
        #expect(ScreenArea.stored(picked: .bottom, opened: .whole) == .bottom)
        #expect(ScreenArea.stored(picked: .safeArea, opened: .whole) == .safeArea)
    }

    /// On a display without a housing a stored `bottom` is shown as the whole screen; saving with that row still
    /// ticked writes nothing, so the cover keeps the owner's default, and picking another row stores it.
    @Test func aProjectedValueSurvivesASaveThatChangesNothing() {
        let display = ScreenAreaDisplay.withoutHousing
        let opened = ScreenArea.bottom.ticked(on: display, releaseHasHelper: true)
        #expect(opened == .whole)
        #expect(ScreenArea.stored(picked: opened, opened: opened) == nil)
        #expect(ScreenArea.stored(picked: .safeArea, opened: opened) == .safeArea)
    }
}
