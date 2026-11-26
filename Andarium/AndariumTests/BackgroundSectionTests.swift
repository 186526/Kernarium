// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// Home's Background section as the application draws it and VoiceOver reads
/// it: one row, "When you leave", with the choice in force as its value and
/// its note under the panel, on an image that passes Android's media through;
/// no section on an image that does not. SwiftUI publishes its accessibility
/// elements only while application accessibility is on (the Simulator
/// preference `ApplicationAccessibilityEnabled`, as `Kernarium/scripts/
/// run-ios-simulator-tests.sh` sets it).
@MainActor
@Suite(.serialized)
struct BackgroundSectionTests {
    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private func model(
        mediaBridge: Int? = nil, offered: Bool? = nil, background: BackgroundMode = .default,
        support: BackgroundSupport = .none, minutes: Int? = nil
    ) -> (AppModel, StubDriver) {
        var host = host
        host.backgroundSupport = support
        var guest = Guest.fresh(on: host)
        guest.background = background
        if let minutes { guest.keepRunningMinutes = minutes }
        let model = AppModel(
            guest: guest, host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages",
                mediaBridge: mediaBridge, appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.launchApplied = true
        if let offered { model.mediaPassthroughOffered = offered }
        return (model, driver)
    }

    private func nodes(in node: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 64 else { return [] }
        var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = node as? UIView { children += view.subviews }
        return [node] + children.flatMap { nodes(in: $0, depth: depth + 1) }
    }

    /// The labels and values of the section once it has laid out, after the
    /// label `expected` is there, or after the layout had its time when none
    /// is expected.
    private func read(_ model: AppModel, expecting expected: String?, in lease: HostWindow.Lease) async throws
        -> (labels: [String], values: [String: String])
    {
        let controller = UIHostingController(rootView: BackgroundSection().environment(model).frame(width: 390))
        lease.window.rootViewController = controller
        var labels: [String] = []
        var values: [String: String] = [:]
        let deadline = ContinuousClock.now + .seconds(expected == nil ? 1 : 10)
        repeat {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            let found = nodes(in: controller.view)
            labels = found.compactMap(\.accessibilityLabel)
            values = [:]
            for node in found {
                if let label = node.accessibilityLabel, let value = node.accessibilityValue { values[label] = value }
            }
            if let expected, labels.contains(expected) { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        return (labels, values)
    }

    @Test func theMediaChoiceIsTheDefaultAndItsNoteIsUnderThePanel() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(offered: true)
        let section = try await read(model, expecting: "When you leave", in: lease)
        #expect(section.labels.contains("Background"), "\(section.labels)")
        #expect(section.values["When you leave"] == "Keep media playing", "\(section.values)")
        #expect(section.labels.contains(BackgroundWords.note(.media)), "\(section.labels)")
    }

    @Test func pauseIsShownWhenItIsTheChoice() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(offered: true, background: .pause)
        let section = try await read(model, expecting: "When you leave", in: lease)
        #expect(section.values["When you leave"] == "Pause Android", "\(section.values)")
        #expect(section.labels.contains(BackgroundWords.note(.pause)), "\(section.labels)")
    }

    @Test func aModeThatDoesNotWorkYetIsShownAsPause() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(offered: true, background: .keepRunning)
        let section = try await read(model, expecting: "When you leave", in: lease)
        #expect(section.values["When you leave"] == "Pause Android", "\(section.values)")
    }

    @Test func anImageWithoutTheMediaReaderHasNoSection() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(mediaBridge: nil)
        #expect(!model.mediaPassthroughOffered)
        let section = try await read(model, expecting: nil, in: lease)
        #expect(!section.labels.contains("Background"), "\(section.labels)")
        #expect(!section.labels.contains("When you leave"), "\(section.labels)")
    }

    @Test func aReaderOfAProtocolVersionTheClientDoesNotSpeakHasNoSection() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        // The release's own manifest says the image carries a reader of a later
        // version, and nothing is offered that this client cannot speak to.
        let (model, _) = model(mediaBridge: MediaBridgeProtocol.version + 1)
        #expect(!model.mediaPassthroughOffered)
        let section = try await read(model, expecting: nil, in: lease)
        #expect(!section.labels.contains("Background"), "\(section.labels)")
        #expect(!section.labels.contains("When you leave"), "\(section.labels)")
    }

    @Test func aReaderOfTheVersionTheClientSpeaksHasTheSection() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(mediaBridge: MediaBridgeProtocol.version)
        #expect(model.mediaPassthroughOffered)
        let section = try await read(model, expecting: "When you leave", in: lease)
        #expect(section.labels.contains("Background"), "\(section.labels)")
        #expect(section.values["When you leave"] == "Keep media playing", "\(section.values)")
    }

    @Test func aChoiceIsStoredAtOnceAndKeptForTheNextEdge() {
        let (model, driver) = model(offered: true)
        #expect(model.backgroundOffer.modes == [.pause, .media])
        model.setBackgroundMode(.pause)
        #expect(model.guest?.background == .pause)
        #expect(driver.savedGuest?.background == .pause)
        #expect(BackgroundModeOffer(mediaPassthrough: true).effective(.pause) == .pause)
    }

    @Test func theChoiceDoesNothingWithoutAGuestOrWhenItIsTheSame() {
        let (model, driver) = model(offered: true)
        model.setBackgroundMode(.media)
        #expect(driver.savedGuest == nil)
        model.guest = nil
        model.setBackgroundMode(.pause)
        #expect(model.guest == nil)
    }

    // MARK: Picture in Picture and Keep running

    @Test func aDeviceThatSupportsThemOffersAllFourChoices() {
        let (model, _) = model(offered: true, support: .all)
        #expect(model.backgroundOffer.modes == [.pause, .media, .pictureInPicture, .keepRunning])
        #expect(model.backgroundModeInForce == .media)
        // Without the media reader the choices are the three that need none.
        let (bare, _) = self.model(mediaBridge: nil, support: .all)
        #expect(bare.backgroundOffer.modes == [.pause, .pictureInPicture, .keepRunning])
        #expect(bare.backgroundOffer.isChoice)
    }

    @Test func aMacWithoutThemShowsTheTwoThereWere() {
        let mac = BackgroundSupport.of(pictureInPictureSupported: false, onMac: true)
        let (model, _) = model(offered: true, support: mac)
        #expect(model.backgroundOffer.modes == [.pause, .media])
        // A stored choice the device cannot offer is in force as Pause and is kept.
        model.guest?.background = .keepRunning
        #expect(model.backgroundModeInForce == .pause)
        #expect(model.guest?.background == .keepRunning)
        #expect(!model.offersKeepRunning)
    }

    @Test func theTimeLimitRowShowsOnlyWhileKeepRunningIsChosen() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (running, _) = model(offered: true, background: .keepRunning, support: .all, minutes: 60)
        let section = try await read(running, expecting: "Time limit", in: lease)
        #expect(section.values["When you leave"] == "Keep running", "\(section.values)")
        #expect(section.values["Time limit"] == "1 hour", "\(section.values)")
        #expect(section.labels.contains(BackgroundWords.note(.keepRunning)), "\(section.labels)")
        let (media, _) = model(offered: true, background: .media, support: .all)
        let other = try await read(media, expecting: "When you leave", in: lease)
        #expect(!other.labels.contains("Time limit"), "\(other.labels)")
    }

    @Test func theTimeLimitIsStoredAtOnceAndOnlyAChoiceIsStored() {
        let (model, driver) = model(offered: true, background: .keepRunning, support: .all)
        #expect(model.guest?.keepRunningMinutes == KeepRunningLimit.defaultMinutes)
        model.setKeepRunningMinutes(120)
        #expect(model.guest?.keepRunningMinutes == 120)
        #expect(driver.savedGuest?.keepRunningMinutes == 120)
        driver.savedGuest = nil
        model.setKeepRunningMinutes(45)
        model.setKeepRunningMinutes(120)
        #expect(model.guest?.keepRunningMinutes == 120)
        #expect(driver.savedGuest == nil)
    }

    @Test func theButtonStartsTheStayWithTheGuestsLimitAndStopsIt() {
        let (model, driver) = model(offered: true, background: .keepRunning, support: .all, minutes: 15)
        model.phase = .running(.normal)
        #expect(model.offersKeepRunning)
        model.toggleKeepRunning()
        #expect(driver.keepRunningAsks == [15])
        // The runtime tells the model where iOS stands; the button then stops it.
        model.keepRunning = .waiting
        model.toggleKeepRunning()
        #expect(driver.keepRunningAsks == [15, nil])
    }

    // MARK: A change of the choice while Android runs (Settings has Home's row)

    @Test func aChoiceWhileAStayWaitsOrRunsEndsItAsStopDoesAndOnlyThen() {
        for stay in [KeepRunningState.waiting, .running] {
            for mode in [BackgroundMode.pause, .media, .pictureInPicture] {
                let (model, driver) = model(offered: true, background: .keepRunning, support: .all)
                model.phase = .running(.normal)
                model.keepRunning = stay
                model.setBackgroundMode(mode)
                #expect(driver.keepRunningAsks == [nil], "\(stay) to \(mode)")
                #expect(driver.backgroundModeChanges == 1, "\(stay) to \(mode)")
            }
            // The same choice again changes nothing, and neither does a stay that is not under way.
            let (same, sameDriver) = model(offered: true, background: .keepRunning, support: .all)
            same.phase = .running(.normal)
            same.keepRunning = stay
            same.setBackgroundMode(.keepRunning)
            #expect(sameDriver.keepRunningAsks.isEmpty && sameDriver.backgroundModeChanges == 0, "\(stay)")
        }
        let (idle, idleDriver) = model(offered: true, background: .keepRunning, support: .all)
        idle.phase = .running(.normal)
        idle.setBackgroundMode(.pictureInPicture)
        #expect(idleDriver.keepRunningAsks.isEmpty, "there is no stay to stop")
        #expect(idleDriver.backgroundModeChanges == 1)
    }

    @Test func aChoiceWhileAStayIsUnderWayEndsItInThePreviewToo() {
        // The Simulator preview has no runtime: the model plays the states alone.
        let (model, _) = model(offered: true, background: .keepRunning, support: .all)
        model.driver = nil
        model.phase = .running(.normal)
        model.toggleKeepRunning()
        #expect(model.keepRunning == .running)
        model.setBackgroundMode(.pause)
        #expect(model.keepRunning == .idle)
    }

    @Test func aChoiceTheDeviceOrTheImageDoesNotOfferChangesNothingInForce() {
        // A Mac that offers neither: Keep running is stored and Pause is in force.
        let mac = BackgroundSupport.of(pictureInPictureSupported: false, onMac: true)
        let (model, driver) = model(offered: true, background: .keepRunning, support: mac)
        model.phase = .running(.normal)
        #expect(model.backgroundModeInForce == .pause)
        model.setBackgroundMode(.pictureInPicture)
        #expect(model.guest?.background == .pictureInPicture, "the choice is stored all the same")
        #expect(driver.keepRunningAsks.isEmpty)
        #expect(driver.backgroundModeChanges == 0)
    }

    @Test func theButtonIsOnlyForAGuestThatChoseKeepRunningInANormalSession() {
        let (other, driver) = model(offered: true, background: .pictureInPicture, support: .all)
        other.phase = .running(.normal)
        #expect(!other.offersKeepRunning)
        other.toggleKeepRunning()
        let (recovery, _) = model(offered: true, background: .keepRunning, support: .all)
        recovery.phase = .running(.recovery)
        #expect(!recovery.offersKeepRunning)
        #expect(driver.keepRunningAsks.isEmpty)
    }
}
