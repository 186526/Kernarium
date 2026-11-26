// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
import UIKit
@testable import Andarium

/// iOS's Bluetooth permission as a test plays it: the access the system reports, and the question it asks the person,
/// answered when the test says.
@MainActor
final class FakeBluetooth: BluetoothAccessSource {
    var access: BluetoothAccess
    private(set) var asked = 0
    private var pending: [@MainActor @Sendable (BluetoothAccess) -> Void] = []

    init(_ access: BluetoothAccess = .notDetermined) { self.access = access }

    func request(_ answered: @escaping @MainActor @Sendable (BluetoothAccess) -> Void) {
        asked += 1
        pending.append(answered)
    }

    /// The person answers the question iOS is showing.
    func answer(_ access: BluetoothAccess) {
        self.access = access
        pending.removeFirst()(access)
    }
}

/// Bluetooth asks iOS when it is turned on, shows itself off and unusable when iOS refuses or the device has none, is
/// read when the guest starts, and keeps the person's choice across launches. Nothing here creates a manager.
@MainActor
struct BluetoothFlowTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private struct Setup {
        let model: AppModel
        let driver: StubDriver
        let system: FakeBluetooth
    }

    private func setup(_ access: BluetoothAccess = .notDetermined, controller: Bool = true, chosen: Bool = false) -> Setup {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18",
            architecture: "arm64, 4 KiB pages", appVersion: "1"
        )
        var guest = Guest.fresh(on: host)
        guest.bluetooth = chosen
        let model = AppModel(guest: guest, host: host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        // A test never opens the system's Settings.
        model.openSettings = {}
        let fake = FakeBluetooth(access)
        if controller { model.bluetooth = BluetoothController(model: model, source: fake) }
        return Setup(model: model, driver: driver, system: fake)
    }

    /// What a start would ask for with the model as it stands: the switch and the access the model holds, through the
    /// start's rule.
    private func startAsks(_ model: AppModel) -> Bool {
        BluetoothStart.requested(
            switchOn: model.guest?.bluetooth == true, authorization: model.bluetoothAccess.authorization,
            releaseOffers: true, compiledIn: true, simulator: false)
    }

    // MARK: The switch

    @Test func itIsOffForANewGuestAndAStartAsksForNothing() {
        let s = setup(.allowed)
        #expect(s.model.guest?.bluetooth == false)
        #expect(!s.model.bluetoothShownOn)
        #expect(!startAsks(s.model))
        #expect(s.system.asked == 0)
    }

    @Test func turningItOnAsksIOSAtOnceAndTheStartAsksOnceItAllows() {
        let s = setup()
        s.model.setBluetooth(true)
        #expect(s.system.asked == 1)
        #expect(s.model.guest?.bluetooth == true)
        #expect(s.model.bluetoothShownOn)
        // Until the person has answered a start asks for nothing.
        #expect(!startAsks(s.model))
        s.system.answer(.allowed)
        #expect(s.model.bluetoothAccess == .allowed)
        #expect(s.model.bluetoothShownOn && startAsks(s.model))
        #expect(s.model.permissionPrompt == nil)
        #expect(s.driver.savedGuest?.bluetooth == true)
    }

    @Test func aRefusalTakesTheChoiceBackAndTheStartAsksForNothing() {
        let s = setup()
        s.model.setBluetooth(true)
        s.system.answer(.denied)
        #expect(s.model.bluetoothAccess == .denied)
        #expect(s.model.guest?.bluetooth == false)
        #expect(!s.model.bluetoothShownOn && !startAsks(s.model))
        #expect(s.driver.savedGuest?.bluetooth == false)
    }

    @Test func iOSIsAskedOnlyOnce() {
        let s = setup()
        s.model.setBluetooth(true)
        s.system.answer(.allowed)
        s.model.setBluetooth(false)
        s.model.setBluetooth(true)
        #expect(s.system.asked == 1)
        #expect(startAsks(s.model))
        s.model.setBluetooth(false)
        #expect(!startAsks(s.model) && s.driver.savedGuest?.bluetooth == false)
    }

    @Test func turningItOffIsImmediateAndAsksNothing() {
        let s = setup()
        s.model.setBluetooth(true)
        // The question is still on screen: turning the switch off answers nothing and cancels the wait.
        s.model.setBluetooth(false)
        #expect(s.model.guest?.bluetooth == false && !s.model.bluetoothShownOn)
        #expect(s.driver.savedGuest?.bluetooth == false)
        #expect(s.system.asked == 1)
        // The answer that comes later does not turn the switch back on.
        s.system.answer(.allowed)
        #expect(s.model.guest?.bluetooth == false && !s.model.bluetoothShownOn)
    }

    @Test func aPreviewWithoutAControllerTakesTheAccessAsGiven() {
        let s = setup(controller: false)
        // The preview states a device with Bluetooth that iOS has not been asked about.
        s.model.bluetoothAccess = .notDetermined
        s.model.setBluetooth(true)
        #expect(s.model.bluetoothShownOn && s.model.bluetoothAccess == .allowed)
    }

    @Test func theChoiceIsStoredWithTheGuestAcrossLaunches() {
        let s = setup(.allowed)
        s.model.setBluetooth(true)
        #expect(s.driver.savedGuest?.bluetooth == true)
        // A launch with the choice stored and access still given finds the switch on.
        let again = setup(.allowed, chosen: true)
        again.model.bluetooth?.refresh()
        #expect(again.model.bluetoothShownOn && startAsks(again.model))
    }

    // MARK: Refused, restricted, absent

    @Test func afterARefusalTheSwitchExplainsAndOffersSettings() {
        let s = setup(.denied)
        var opened = 0
        s.model.openSettings = { opened += 1 }
        s.model.setBluetooth(true)
        #expect(s.model.permissionPrompt == .bluetooth)
        #expect(s.model.guest?.bluetooth == false)
        #expect(s.system.asked == 0)
        #expect(opened == 0)
        s.model.openBluetoothSettings()
        #expect(opened == 1 && s.model.bluetoothAwaitsSettings)
    }

    @Test func allowingItInSettingsTurnsTheSwitchTheyTappedOnWhenAndariumIsActive() {
        let s = setup(.denied)
        s.model.setBluetooth(true)
        s.model.openBluetoothSettings()
        #expect(!s.model.bluetoothShownOn)
        s.system.access = .allowed
        s.model.bluetooth?.refresh()
        #expect(s.model.bluetoothShownOn && startAsks(s.model))
        #expect(s.driver.savedGuest?.bluetooth == true)
        #expect(!s.model.bluetoothAwaitsSettings)
    }

    @Test func comingBackFromSettingsWithoutAccessLeavesTheSwitchOff() {
        let s = setup(.denied)
        s.model.setBluetooth(true)
        s.model.openBluetoothSettings()
        s.model.bluetooth?.refresh()
        #expect(!s.model.bluetoothShownOn && s.model.guest?.bluetooth == false)
        #expect(!s.model.bluetoothAwaitsSettings, "the wait ends with the first answer that is not a question")
        // Access given later, with nobody waiting for it, turns nothing on.
        s.system.access = .allowed
        s.model.bluetooth?.refresh()
        #expect(!s.model.bluetoothShownOn && s.model.guest?.bluetooth == false)
    }

    @Test func accessTakenAwayInTheBackgroundTurnsTheSwitchOffOnActivation() {
        let s = setup(.allowed, chosen: true)
        #expect(s.model.bluetoothShownOn && startAsks(s.model))
        s.system.access = .denied
        s.model.bluetooth?.refresh()
        #expect(!s.model.bluetoothShownOn && s.model.guest?.bluetooth == false)
        #expect(!startAsks(s.model))
        #expect(s.driver.savedGuest?.bluetooth == false)
    }

    @Test func aChoiceWhoseAccessWasResetIsTurnedOffUnlessAQuestionIsUnderWay() {
        let s = setup(.notDetermined, chosen: true)
        // Stored on while iOS has not been asked and nobody is asking: a choice made under access that has ended.
        #expect(!s.model.bluetoothShownOn)
        s.model.bluetooth?.refresh()
        #expect(s.model.guest?.bluetooth == false && s.driver.savedGuest?.bluetooth == false)
    }

    @Test func aRestrictedRadioIsExplainedAndNeverAsked() {
        let s = setup(.restricted)
        s.model.setBluetooth(true)
        #expect(s.model.permissionPrompt == .bluetooth)
        #expect(s.model.guest?.bluetooth == false && s.system.asked == 0)
    }

    @Test func aDeviceWithoutBluetoothCannotTurnItOnAndKeepsAChoiceMadeBefore() {
        let s = setup(.unavailable, chosen: true)
        s.model.bluetooth?.refresh()
        // The row shows the switch off and disabled and a start asks for nothing, but the choice is not taken back.
        #expect(s.model.guest?.bluetooth == true)
        #expect(!s.model.bluetoothShownOn && !s.model.bluetoothAccess.offered)
        #expect(!startAsks(s.model))
        #expect(s.driver.savedGuest == nil, "nothing was written for it")
        s.model.setBluetooth(true)
        #expect(!s.model.bluetoothShownOn)
        #expect(s.model.permissionPrompt == nil && s.system.asked == 0)
        // The device gives access again: the switch is on as the person left it.
        s.system.access = .allowed
        s.model.bluetooth?.refresh()
        #expect(s.model.bluetoothShownOn && startAsks(s.model))
    }

    @Test func aDeviceWithoutBluetoothTurnedOffStaysOff() {
        let s = setup(.unavailable, chosen: false)
        s.model.bluetooth?.refresh()
        s.model.setBluetooth(true)
        #expect(s.model.guest?.bluetooth == false && !s.model.bluetoothShownOn)
        #expect(s.driver.savedGuest == nil)
    }

    @Test func theOtherChoicesAreLeftAlone() {
        let s = setup(.notDetermined)
        s.model.guest?.camera = true
        s.model.guest?.location = true
        s.model.setBluetooth(true)
        s.system.answer(.denied)
        #expect(s.model.guest?.camera == true && s.model.guest?.location == true)
        #expect(s.model.cameraAccess == .unavailable && s.model.permissionPrompt == nil)
    }
}

/// The words of the Bluetooth setting, as the owner approved them, and where each shows.
@MainActor
struct BluetoothWordsTests {
    private let all: [BluetoothAccess] = [.unavailable, .notDetermined, .restricted, .denied, .allowed]

    @Test func theRowIsTitledBluetoothAndTheNoteMentionsPairing() {
        #expect(BluetoothWords.title == "Bluetooth")
        #expect(BluetoothWords.note == "Only Bluetooth Low Energy devices that don\u{2019}t need pairing.")
    }

    @Test func theNoteIsTheLineWhileTheSwitchCanBeUsedAndTheReasonOtherwise() {
        #expect(BluetoothWords.detail(for: .notDetermined) == BluetoothWords.note)
        #expect(BluetoothWords.detail(for: .allowed) == BluetoothWords.note)
        #expect(BluetoothWords.detail(for: .denied) == "Not allowed in Settings")
        #expect(BluetoothWords.detail(for: .restricted) == "Restricted on this device")
        #expect(BluetoothWords.detail(for: .unavailable) == "This device has no Bluetooth to share.")
    }

    @Test func theNotesForRefusedAccessAreTheOnesTheOtherRowsUse() {
        #expect(BluetoothWords.denied == CameraWords.denied && BluetoothWords.denied == CapabilityWords.microphoneDenied)
        #expect(BluetoothWords.restricted == CameraWords.restricted)
    }

    @Test func onlyAnExplainingSwitchHasAHint() {
        #expect(
            BluetoothWords.hint(for: .denied)
                == "Andarium is not allowed to use Bluetooth. Turning this on offers to open Settings.")
        #expect(
            BluetoothWords.hint(for: .restricted)
                == "Bluetooth is restricted on this device. Turning this on explains why.")
        for access in all where access != .denied && access != .restricted {
            #expect(BluetoothWords.hint(for: access) == "", "\(access)")
        }
    }

    @Test func aRefusalIsExplainedWithAWayToSettings() {
        let alert = BluetoothWords.alert(for: .denied)
        #expect(alert?.title == "Allow Bluetooth access")
        #expect(
            alert?.message
                == "iOS is not allowing Andarium to use Bluetooth. Turn on Bluetooth for Andarium in Settings, then come back to use it."
        )
        #expect(alert?.offersSettings == true)
    }

    @Test func aRestrictionIsExplainedAndNeverOffersSettings() {
        let alert = BluetoothWords.alert(for: .restricted)
        #expect(alert?.title == "Bluetooth is restricted")
        #expect(
            alert?.message
                == "This device\u{2019}s settings, such as Screen Time or a profile, do not let apps use Bluetooth, so Andarium cannot share it."
        )
        #expect(alert?.offersSettings == false)
    }

    @Test func noOtherAccessHasAnAlert() {
        for access in all where access != .denied && access != .restricted {
            #expect(BluetoothWords.alert(for: access) == nil, "\(access)")
        }
    }

    @Test func noApostropheInTheWordsIsAnASCIIOne() {
        let texts = [BluetoothWords.note] + all.compactMap { BluetoothWords.alert(for: $0)?.message }
        for text in texts { #expect(!text.contains("'"), "\(text)") }
    }

    @Test func theSymbolExistsOnTheOSFloor() {
        #expect(UIImage(systemName: BluetoothRow.symbol) != nil)
    }
}

/// Where the row is offered: a build that has Bluetooth and a release that names it, and only there.
@MainActor
struct BluetoothOfferTests {
    @Test func theRowIsOfferedOnlyWhereTheBuildHasItAndTheReleaseNamesIt() {
        for compiledIn in [false, true] {
            for names in [false, true] {
                #expect(
                    BluetoothFeature.offered(byRelease: names, compiledIn: compiledIn) == (compiledIn && names),
                    "build \(compiledIn), release \(names)")
            }
        }
    }

    @Test func aBuildWithTheConditionHasTheFeature() {
        #if ANDARIUM_BLUETOOTH
        #expect(BluetoothFeature.compiledIn)
        #else
        #expect(!BluetoothFeature.compiledIn)
        #endif
        #expect(BluetoothFeature.offered(byRelease: true) == BluetoothFeature.compiledIn)
        #expect(!BluetoothFeature.offered(byRelease: false))
    }

    @Test func theRowsAreLocationMicrophoneCameraBluetoothHapticsAndBluetoothIsAbsentUnlessOffered() {
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: true, bluetoothOffered: true)
                == [.location, .microphone, .camera, .bluetooth, .haptics])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: true, bluetoothOffered: false)
                == [.location, .microphone, .camera, .haptics])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: false, bluetoothOffered: true)
                == [.location, .microphone, .camera, .bluetooth])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: false, bluetoothOffered: BluetoothFeature.offered(byRelease: false))
                == [.location, .microphone, .camera])
        #expect(
            CapabilitiesSection.rows(
                hapticsAvailable: false, bluetoothOffered: BluetoothFeature.offered(byRelease: true, compiledIn: false))
                == [.location, .microphone, .camera])
    }

    @Test func aNewModelOffersNothing() {
        let model = AppModel(
            guest: nil,
            host: HostDevice(
                name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]),
                freeStorageBytes: 40_000_000_000),
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        #expect(!model.bluetoothOffered && model.bluetoothAccess == .unavailable)
    }
}

#if FEEDBACK_MAIL
/// The mail's information block says what the model holds of Bluetooth, and nothing where nothing is offered.
@MainActor
struct BluetoothFeedbackInformationTests {
    private func model(guest: Bool = true) -> AppModel {
        let host = HostDevice(
            name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000)
        return AppModel(
            guest: guest ? Guest.fresh(on: host) : nil, host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
    }

    private func bluetoothLine(_ model: AppModel) -> String? {
        model.feedbackInformation().lines.first { $0.hasPrefix("Bluetooth") }
    }

    @Test func aBuildAndReleaseThatOfferBluetoothSayWhereItStands() {
        let model = model()
        model.bluetoothOffered = true
        model.bluetoothAccess = .notDetermined
        #expect(bluetoothLine(model) == "Bluetooth: off")
        model.guest?.bluetooth = true
        #expect(bluetoothLine(model) == "Bluetooth: on, iOS access not asked")
        model.bluetoothAccess = .allowed
        #expect(bluetoothLine(model) == "Bluetooth: on, iOS access allowed")
        #expect(model.feedbackInformation().lines.last == "Bluetooth: on, iOS access allowed")
        model.bluetoothAccess = .denied
        #expect(bluetoothLine(model) == "Bluetooth: on, iOS access not allowed")
        model.bluetoothAccess = .restricted
        #expect(bluetoothLine(model) == "Bluetooth: on, iOS access restricted")
    }

    @Test func thereIsNoLineWhereBluetoothIsNotOffered() {
        let model = model()
        model.bluetoothAccess = .allowed
        model.guest?.bluetooth = true
        // The build or the release does not offer it.
        #expect(!model.bluetoothOffered && bluetoothLine(model) == nil)
        // The Simulator has none to say anything of, and before a virtual machine there is no choice.
        model.bluetoothOffered = true
        model.bluetoothAccess = .unavailable
        #expect(bluetoothLine(model) == nil)
        let without = self.model(guest: false)
        without.bluetoothOffered = true
        without.bluetoothAccess = .allowed
        #expect(bluetoothLine(without) == nil)
    }
}
#endif
