// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Testing

@testable import Andarium

/// The environment names a harness launch uses are the application's
/// (`Andarium/README.md#automation`).
struct LaunchEnvironmentTests {
    @Test func everySettingHasItsOwnName() {
        let names = LaunchOverrides.Setting.allCases.map { LaunchOverrides.environmentName($0) }
        #expect(Set(names).count == LaunchOverrides.Setting.allCases.count)
    }

    @Test func readsTheNamesOfKernariumAndAndarium() {
        let overrides = LaunchOverrides(
            environment: [
                "KERNARIUM_VCPU_COUNT": "2",
                "KERNARIUM_GUEST_MEMORY_MIB": "1536",
                "KERNARIUM_ANDROID_DISK_SIZE_GIB": "32",
                "KERNARIUM_DISPLAY_SCALE": "1.5",
                "ANDARIUM_START": "recovery",
                "ANDARIUM_ERASE": "1",
                "ANDARIUM_STATS": "1",
                "ANDARIUM_GUEST_INSTANCE": "legacy-test",
            ],
            processorCount: 6
        )
        #expect(overrides.vCPUCount == 2)
        #expect(overrides.memoryMiB == 1536)
        #expect(overrides.capacityGiB == 32)
        #expect(overrides.displayScale == .factor(1.5))
        #expect(overrides.start == .recovery)
        #expect(overrides.erase)
        #expect(overrides.statistics == true)
        #expect(overrides.instance == "legacy-test")
    }

    @Test func theDisplayScaleIsStatedByNameOrByTheEarlierRetinaName() {
        func stated(_ environment: [String: String]) -> GuestDisplayScale? {
            LaunchOverrides(environment: environment, processorCount: 6).displayScale
        }
        #expect(stated(["KERNARIUM_DISPLAY_SCALE": "native"]) == .native)
        #expect(stated(["KERNARIUM_DISPLAY_SCALE": "1"]) == .points)
        // What harnesses stated before the scale: on is native, off is 1.0.
        #expect(stated(["KERNARIUM_RETINA_MODE": "1"]) == .native)
        #expect(stated(["KERNARIUM_RETINA_MODE": "0"]) == .points)
        #expect(stated(["KERNARIUM_DISPLAY_SCALE": "2", "KERNARIUM_RETINA_MODE": "1"]) == .factor(2))
        #expect(stated(["KERNARIUM_DISPLAY_SCALE": "sharpest"]) == nil)
    }

    @Test func isolatedGuestsHaveSeparateStorage() {
        let ordinary = AppEntry.guestDirectory()
        let isolated = AppEntry.guestDirectory(instance: "legacy-test")
        #expect(ordinary.lastPathComponent == "Guest")
        #expect(isolated.lastPathComponent == "legacy-test")
        #expect(isolated.deletingLastPathComponent().lastPathComponent == "TestGuests")
        #expect(isolated != ordinary)
    }

    @Test func theThermalStateIsStatedByNameAndAnythingElseIsNoSetting() {
        #expect(ThermalOverride.environmentName == "ANDARIUM_THERMAL_STATE")
        for (word, state) in [
            ("nominal", HostThermalState.nominal), ("fair", .fair), ("serious", .serious), ("critical", .critical),
            ("Serious", .serious),
        ] {
            #expect(ThermalOverride.stated(in: ["ANDARIUM_THERMAL_STATE": word]) == state, "\(word)")
        }
        for word in ["", "hot", "3", "emergency", "serious "] {
            #expect(ThermalOverride.stated(in: ["ANDARIUM_THERMAL_STATE": word]) == nil, "\(word)")
        }
        #expect(ThermalOverride.stated(in: [:]) == nil)
    }

    @Test func aLaunchThatStatesTheThermalStateIsAHarnesss() {
        let none = LaunchOverrides(environment: [:], processorCount: 4)
        #expect(AppEntry.isPersonsLaunch(overrides: none, environment: [:]))
        #expect(!AppEntry.isPersonsLaunch(overrides: none, environment: ["ANDARIUM_THERMAL_STATE": "serious"]))
    }

    @Test func theHapticsSettingSilencesALaunchOnlyWhenItIsZero() {
        #expect(HapticsLaunch.environmentName == "ANDARIUM_HAPTICS")
        #expect(HapticsLaunch.silences(in: ["ANDARIUM_HAPTICS": "0"]))
        // Anything else is no setting, and the person's switch decides.
        for word in ["", "1", "off", "false", "00", "0 "] {
            #expect(!HapticsLaunch.silences(in: ["ANDARIUM_HAPTICS": word]), "\(word)")
        }
        #expect(!HapticsLaunch.silences(in: [:]))
    }

    @Test func aLaunchThatOnlySilencesHapticsIsStillThePersonsLaunch() {
        // A silent phone makes no other difference to the launch: it stays one
        // that announces the release notes, and no setting `LaunchOverrides`
        // holds, so the pointer, statistics and JIT keep the person's choices.
        let environment = ["ANDARIUM_HAPTICS": "0"]
        let overrides = LaunchOverrides(environment: environment, processorCount: 4)
        #expect(overrides.isEmpty)
        #expect(AppEntry.isPersonsLaunch(overrides: overrides, environment: environment))
    }

    @MainActor
    @Test func theModelOfASilencedLaunchPlaysNoHapticsAndKeepsTheChoice() {
        let entry = AppEntry.fromArguments()
        let silenced = entry.makeModel(environment: ["ANDARIUM_HAPTICS": "0"])
        #expect(silenced.hapticsSilencedByLaunch)
        #expect(!silenced.hapticsPlays)
        // The switch is the person's and reads as stored.
        #expect(silenced.hapticsOn)
        for environment in [[:], ["ANDARIUM_HAPTICS": "1"]] as [[String: String]] {
            let model = entry.makeModel(environment: environment)
            #expect(!model.hapticsSilencedByLaunch)
            #expect(model.hapticsPlays == model.hapticsOn)
        }
    }

    /// A UI test's input-probe launch builds its model on a path of its own.
    /// It is an automated run too, and the side keys it opens must stay as
    /// silent as the ordinary launch's: both flags together.
    @MainActor
    @Test func anInputProbeLaunchAppliesTheSilentPhoneToo() {
        let entry = AppEntry.fromArguments()
        let both = entry.makeModel(environment: ["ANDARIUM_INPUT_PROBE": "1", "ANDARIUM_HAPTICS": "0"])
        #expect(both.inputProbe != nil, "the probe's model, not the ordinary launch's")
        #expect(both.hapticsSilencedByLaunch)
        #expect(!both.interfaceFeedbackPlays)
        #expect(both.hapticsOn)
        // The probe alone silences nothing.
        for environment in [["ANDARIUM_INPUT_PROBE": "1"], ["ANDARIUM_INPUT_PROBE": "1", "ANDARIUM_HAPTICS": "1"]] {
            let probe = entry.makeModel(environment: environment)
            #expect(probe.inputProbe != nil)
            #expect(!probe.hapticsSilencedByLaunch)
            #expect(probe.interfaceFeedbackPlays)
        }
        // And the silent phone alone is not the probe.
        #expect(entry.makeModel(environment: ["ANDARIUM_HAPTICS": "0"]).inputProbe == nil)
    }

    /// A harness whose only mark is an environment value has an empty
    /// `LaunchOverrides`, yet it is not the person's launch: the AOT row
    /// starts on for it and keeps nothing, so that the person's choice is
    /// neither inherited nor overwritten.
    @Test func everyHarnessLaunchStartsTheAotRowOnAndKeepsNothing() throws {
        let name = "andarium-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TranslatedLibrariesPreference(defaults: defaults)
        preference.keep(false)
        let marks: [[String: String]] = [
            ["ANDARIUM_JIT": "0"], ["ANDARIUM_JIT": "1"],
            ["ANDARIUM_THERMAL_STATE": "serious"], ["ANDARIUM_HEAT_LIMIT": "0"],
            ["ANDARIUM_INPUT_PROBE": "1"], ["ANDARIUM_OLD_APPS_PROBE": "1"],
            ["ANDARIUM_ANDROID_APPS_PROBE": "1"], ["XCTestConfigurationFilePath": "/tmp/x"],
        ]
        for environment in marks {
            let overrides = LaunchOverrides(environment: environment, processorCount: 4)
            let launch = AppEntry.translatedLibrariesLaunch(
                overrides: overrides, environment: environment, preference: preference)
            #expect(launch.isOn, "\(environment)")
            #expect(!launch.keepsChanges, "\(environment)")
        }
        // The person's own launch restores what they chose and keeps changes.
        let own = AppEntry.translatedLibrariesLaunch(
            overrides: LaunchOverrides(environment: [:], processorCount: 4), environment: [:], preference: preference)
        #expect(!own.isOn)
        #expect(own.keepsChanges)
        // A launch that states a setting through the overrides is a harness's too.
        let stated = ["KERNARIUM_ANDROID_BOOT_MODE": "recovery"]
        let recovery = AppEntry.translatedLibrariesLaunch(
            overrides: LaunchOverrides(environment: stated, processorCount: 4), environment: stated, preference: preference)
        #expect(recovery.isOn)
        #expect(!recovery.keepsChanges)
    }

    /// The same through the model the application builds, with the person's
    /// choice stored where the application reads it.
    @MainActor
    @Test func theModelOfAJitOnlyLaunchDoesNotInheritAnAotChoice() {
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: TranslatedLibrariesPreference.key)
        defer {
            if let kept { defaults.set(kept, forKey: TranslatedLibrariesPreference.key) }
            else { defaults.removeObject(forKey: TranslatedLibrariesPreference.key) }
        }
        TranslatedLibrariesPreference(defaults: defaults).keep(false)
        let entry = AppEntry.fromArguments()
        let harness = entry.makeModel(environment: ["ANDARIUM_JIT": "0"])
        #expect(harness.translatedLibrariesOn)
        #expect(harness.translatedLibrariesDecidedByLaunch)
        #expect(harness.translatedLibrariesToKeep == nil)
        let person = entry.makeModel(environment: [:])
        #expect(!person.translatedLibrariesOn)
        #expect(!person.translatedLibrariesDecidedByLaunch)
    }

    /// A harness launch states Home's AOT row for its run (`ANDARIUM_AOT`), which
    /// is how a device run measures an engine with and without the translated
    /// libraries; it is not the person's launch and keeps nothing.
    @Test func aHarnessLaunchThatStatesTheAotRowStartsAsStatedAndKeepsNothing() throws {
        let name = "andarium-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = TranslatedLibrariesPreference(defaults: defaults)
        preference.keep(true)
        for (value, expected) in [("0", false), ("1", true)] {
            let environment = ["ANDARIUM_AOT": value]
            let overrides = LaunchOverrides(environment: environment, processorCount: 4)
            #expect(TranslatedLibrariesLaunch.stated(in: environment) == expected)
            #expect(!AppEntry.isPersonsLaunch(overrides: overrides, environment: environment), "\(value)")
            let launch = AppEntry.translatedLibrariesLaunch(
                overrides: overrides, environment: environment, preference: preference)
            #expect(launch.isOn == expected, "\(value)")
            #expect(!launch.keepsChanges, "\(value)")
        }
        #expect(preference.isOn, "a launch changed what the person chose")
        // Anything else is no setting: the launch is the person's own.
        for value in ["", "yes", "2", "off"] {
            let environment = ["ANDARIUM_AOT": value]
            #expect(TranslatedLibrariesLaunch.stated(in: environment) == nil, "\(value)")
            #expect(AppEntry.isPersonsLaunch(
                overrides: LaunchOverrides(environment: environment, processorCount: 4), environment: environment), "\(value)")
        }
        #expect(TranslatedLibrariesLaunch.stated(in: [:]) == nil)
    }

    /// The same through the model the application builds.
    @MainActor
    @Test func theModelOfALaunchThatStatesTheAotRowTakesItAndKeepsNothing() {
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: TranslatedLibrariesPreference.key)
        defer {
            if let kept { defaults.set(kept, forKey: TranslatedLibrariesPreference.key) }
            else { defaults.removeObject(forKey: TranslatedLibrariesPreference.key) }
        }
        TranslatedLibrariesPreference(defaults: defaults).keep(true)
        let entry = AppEntry.fromArguments()
        let off = entry.makeModel(environment: ["ANDARIUM_AOT": "0"])
        #expect(!off.translatedLibrariesOn)
        #expect(off.translatedLibrariesDecidedByLaunch)
        #expect(off.translatedLibrariesToKeep == nil)
        let on = entry.makeModel(environment: ["ANDARIUM_AOT": "1"])
        #expect(on.translatedLibrariesOn)
        #expect(on.translatedLibrariesDecidedByLaunch)
        #expect(TranslatedLibrariesPreference(defaults: defaults).isOn, "the launch replaced the person's choice")
    }

    /// The model the application builds: a harness launch (one that states any setting) starts the whole
    /// screen on the default and keeps nothing, and the person's own launch reads what is stored.
    @MainActor
    @Test func theModelOfAHarnessLaunchDoesNotInheritTheWholeScreenChoice() {
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: WholeScreenPreference.key)
        defer {
            if let kept { defaults.set(kept, forKey: WholeScreenPreference.key) }
            else { defaults.removeObject(forKey: WholeScreenPreference.key) }
        }
        let stored = !WholeScreenPreference.defaultIsOn
        WholeScreenPreference(defaults: defaults).keep(stored)
        var states = LaunchOverrides()
        states.statistics = false
        let harness = AppEntry(overrides: states).makeModel()
        #expect(harness.wholeScreen == WholeScreenPreference.defaultIsOn)
        #expect(harness.wholeScreenDecidedByLaunch)
        #expect(harness.wholeScreenToKeep == nil)
        let person = AppEntry(overrides: LaunchOverrides()).makeModel()
        #expect(person.wholeScreen == stored)
        #expect(!person.wholeScreenDecidedByLaunch)
        #expect(person.wholeScreenToKeep == stored)
    }

    /// The model the application builds reads the person's kept opacity of the
    /// closed side keys, and starts at the default where none is kept.
    @MainActor
    @Test func theModelOfAPersonsLaunchReadsTheKeptSideKeysOpacity() {
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: SideKeysPreference.key)
        defer {
            if let kept { defaults.set(kept, forKey: SideKeysPreference.key) }
            else { defaults.removeObject(forKey: SideKeysPreference.key) }
        }
        let entry = AppEntry.fromArguments()
        defaults.removeObject(forKey: SideKeysPreference.key)
        #expect(entry.makeModel(environment: [:]).sideKeysIdleOpacity == SideKeysPreference.defaultIdleOpacity)
        SideKeysPreference(defaults: defaults).keep(0.3)
        #expect(entry.makeModel(environment: [:]).sideKeysIdleOpacity == 0.3)
    }

    /// Every harness launch, whatever its only mark, starts the closed keys
    /// opaque and keeps nothing, so that a capture or a measured run never
    /// catches a fade and the person's choice is neither inherited nor
    /// overwritten.
    @Test func everyHarnessLaunchStartsTheSideKeysOpaqueAndKeepsNothing() throws {
        let name = "andarium-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preference = SideKeysPreference(defaults: defaults)
        preference.keep(0.3)
        let marks: [[String: String]] = [
            ["ANDARIUM_JIT": "0"], ["ANDARIUM_THERMAL_STATE": "serious"], ["ANDARIUM_HEAT_LIMIT": "0"],
            ["ANDARIUM_INPUT_PROBE": "1"], ["ANDARIUM_OLD_APPS_PROBE": "1"], ["XCTestConfigurationFilePath": "/tmp/x"],
            ["KERNARIUM_ANDROID_BOOT_MODE": "recovery"],
        ]
        for environment in marks {
            let overrides = LaunchOverrides(environment: environment, processorCount: 4)
            let launch = AppEntry.sideKeysLaunch(overrides: overrides, environment: environment, preference: preference)
            #expect(launch.idleOpacity == 1, "\(environment)")
            #expect(!launch.keepsChanges, "\(environment)")
        }
        let own = AppEntry.sideKeysLaunch(
            overrides: LaunchOverrides(environment: [:], processorCount: 4), environment: [:], preference: preference)
        #expect(own.idleOpacity == 0.3)
        #expect(own.keepsChanges)
    }

    /// The same through the model the application builds, and through the
    /// input probe's path.
    @MainActor
    @Test func theModelOfAHarnessLaunchHasOpaqueSideKeysAndKeepsNothing() {
        let defaults = UserDefaults.standard
        let kept = defaults.object(forKey: SideKeysPreference.key)
        defer {
            if let kept { defaults.set(kept, forKey: SideKeysPreference.key) }
            else { defaults.removeObject(forKey: SideKeysPreference.key) }
        }
        SideKeysPreference(defaults: defaults).keep(0.3)
        let entry = AppEntry.fromArguments()
        for environment in [["ANDARIUM_JIT": "0"], ["ANDARIUM_INPUT_PROBE": "1"]] {
            let harness = entry.makeModel(environment: environment)
            #expect(harness.sideKeysIdleOpacity == 1, "\(environment)")
            #expect(harness.sideKeysIdleOpacityToKeep == nil, "\(environment)")
        }
        let person = entry.makeModel(environment: [:])
        #expect(person.sideKeysIdleOpacity == 0.3)
        #expect(person.sideKeysIdleOpacityToKeep == 0.3)
    }

    @Test func kernariumsBootModeAsksForARecoveryStartOnly() {
        #expect(LaunchOverrides(environment: ["KERNARIUM_ANDROID_BOOT_MODE": "recovery"], processorCount: 4).start == .recovery)
        #expect(LaunchOverrides(environment: ["KERNARIUM_ANDROID_BOOT_MODE": "normal"], processorCount: 4).start == nil)
        #expect(LaunchOverrides(environment: [:], processorCount: 4).isEmpty)
    }
}
