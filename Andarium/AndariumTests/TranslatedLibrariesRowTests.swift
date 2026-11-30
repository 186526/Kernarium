// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// Home's AOT row as the application draws it: a row of the Performance
/// section, below "120 Hz" where that is offered and above JIT's status;
/// there only in a build that carries the translated-code framework;
/// its switch is the person's choice (on for a fresh model); and it works the
/// same while the next start runs on the JIT engine, which uses the translated
/// code as the gadget engine does. What a start states to the runtime follows
/// the same facts.
@MainActor
@Suite(.serialized)
struct TranslatedLibrariesRowTests {
    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private func fixture(
        carried: Bool, jit: Bool = true, highRefresh: Bool = false
    ) -> (model: AppModel, driver: StubDriver) {
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1
        )
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.jitAvailable = jit
        model.translatedLibrariesAvailable = carried
        if highRefresh {
            // A screen that shows 120 frames a second is offered "120 Hz".
            model.statedNativeScale = 3
            model.statedDisplayPoints = CGSize(width: 402, height: 778)
            model.screenDidChange(nativeScale: 3, maximumFramesPerSecond: 120)
            model.displayPointsDidChange(CGSize(width: 402, height: 778))
            model.launchApplied = true
        }
        return (model, driver)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// The switches under `view`, top to bottom.
    private func switches(in view: UIView) -> [UISwitch] {
        var found: [UISwitch] = []
        func walk(_ node: UIView) {
            if let control = node as? UISwitch { found.append(control) }
            for child in node.subviews { walk(child) }
        }
        walk(view)
        return found.sorted {
            $0.convert($0.bounds, to: view).minY < $1.convert($1.bounds, to: view).minY
        }
    }

    /// Every accessibility node under `node`.
    private func nodes(in node: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 64 else { return [] }
        var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = node as? UIView { children += view.subviews }
        return [node] + children.flatMap { nodes(in: $0, depth: depth + 1) }
    }

    /// The nodes of the AOT row (the ones whose label starts with its title)
    /// once the label `expected` is there, or after ten seconds. SwiftUI
    /// publishes its accessibility elements only while application
    /// accessibility is on (the Simulator preference
    /// `ApplicationAccessibilityEnabled`, as `Kernarium/scripts/run-ios-simulator-tests.sh`
    /// sets it).
    private func aotRow(in view: UIView, expecting expected: String) async -> [NSObject] {
        var found: [NSObject] = []
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            found = nodes(in: view).filter { ($0.accessibilityLabel ?? "").hasPrefix("AOT") }
            if found.contains(where: { $0.accessibilityLabel == expected }) { break }
            try? await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        return found
    }

    /// The node of the JIT status once it is there: its label starts with the
    /// state's title (the note beneath it, which starts alike, is not it).
    private func jitRow(in view: UIView) async -> NSObject? {
        var found: NSObject?
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            found = nodes(in: view).first {
                let label = $0.accessibilityLabel ?? ""
                return label.hasPrefix("JIT is") && label != JitStatusLook.experimentalNote
            }
            if found != nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        return found
    }

    /// A debugger is attached and has prepared the memory for the guest: the
    /// next start runs on the JIT.
    private func makeJitActive(_ model: AppModel, _ driver: StubDriver) async {
        driver.debuggerAttached = true
        model.prepareJitIfAttached()
        await model.waitForJit()
    }

    /// Hosts the section the rows are in, on the application's window at a
    /// phone's width. A section that is not there draws nothing, so the caller
    /// says how many switches to wait for, and an absent one is given the time
    /// it would take to appear.
    private func hosted(
        _ model: AppModel, switches count: Int, in lease: HostWindow.Lease
    ) async throws -> UIHostingController<some View> {
        let controller = UIHostingController(rootView: HomePerformanceSection().environment(model).frame(width: 390))
        lease.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        let drawn = await eventually {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            return switches(in: controller.view).count == count
        }
        let seen = switches(in: controller.view).count
        try #require(drawn, "the section drew \(seen) switches, not \(count); is ApplicationAccessibilityEnabled on?")
        if count == 0 {
            // Give a section that should not be there the time it would take.
            try? await Task.sleep(for: .milliseconds(400))
            controller.view.layoutIfNeeded()
            #expect(switches(in: controller.view).isEmpty)
        }
        return controller
    }

    @Test func aFreshModelWantsTheLibrariesAndCarriesNoRow() {
        let fresh = fixture(carried: false).model
        #expect(fresh.translatedLibrariesOn)
        #expect(!fresh.translatedLibrariesAvailable)
        #expect(fresh.translatedLibrariesToKeep == true)
    }

    @Test func theRowIsThereOnlyInABuildThatCarriesTheLibraries() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        // The JIT status alone: it has no switch, and no framework means no row.
        _ = try await hosted(fixture(carried: false).model, switches: 0, in: lease)
        // With the framework, a switch is there, above JIT's status.
        let carried = try await hosted(fixture(carried: true).model, switches: 1, in: lease)
        let control = try #require(switches(in: carried.view).first)
        #expect(control.isOn)
        #expect(control.isEnabled)
    }

    @Test func theRowIsAboveJitInTheSameSection() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true)
        let controller = try await hosted(model, switches: 1, in: lease)
        let aot = try #require(switches(in: controller.view).first)
        // The AOT switch, on by default, is above JIT's status: the
        // Performance section draws both, so the AOT row is a row of that
        // section.
        #expect(aot.isOn)
        let jit = try #require(await jitRow(in: controller.view), "no JIT status; is ApplicationAccessibilityEnabled on?")
        #expect(aot.accessibilityFrame.maxY < jit.accessibilityFrame.minY, "the AOT switch is not above the JIT status")
    }

    @Test func theRowIsBelowTheHundredAndTwentyHertzRowAndAboveJit() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true, highRefresh: true)
        model.translatedLibrariesOn = false
        let controller = try await hosted(model, switches: 2, in: lease)
        let all = switches(in: controller.view)
        // "120 Hz" is off at first and AOT is off here: the order is the
        // section's, whatever the states, with JIT's status below both.
        #expect(all.map(\.isOn) == [false, false], "120 Hz, AOT")
        let frames = all.map { $0.convert($0.bounds, to: controller.view) }
        #expect(frames[0].maxY < frames[1].minY, "\(frames)")
        #expect(frames.allSatisfy { abs($0.maxX - frames[0].maxX) < 1 }, "one panel: \(frames)")
        let jit = try #require(await jitRow(in: controller.view), "no JIT status; is ApplicationAccessibilityEnabled on?")
        #expect(all[1].accessibilityFrame.maxY < jit.accessibilityFrame.minY, "JIT is not below AOT")
    }

    @Test func aBuildWithoutAJitHasTheRowAloneInTheSection() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true, jit: false)
        let controller = try await hosted(model, switches: 1, in: lease)
        #expect(switches(in: controller.view).first?.isOn == true)
        // Neither framework nor JIT: no section at all.
        let bare = fixture(carried: false, jit: false).model
        _ = try await hosted(bare, switches: 0, in: lease)
    }

    @Test func noGuestNoRow() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (empty, _) = fixture(carried: true)
        empty.guest = nil
        _ = try await hosted(empty, switches: 0, in: lease)
    }

    @Test func theSwitchIsThePersonsChoiceAndRoundTrips() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true)
        let before = model.guest
        let controller = try await hosted(model, switches: 1, in: lease)
        var control = try #require(switches(in: controller.view).first)
        control.setOn(false, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(await eventually { !model.translatedLibrariesOn })
        // It changes nothing in the guest or in the JIT until a start.
        #expect(model.guest == before)
        #expect(model.jitStatus.state == .off)

        control = try #require(switches(in: controller.view).first)
        #expect(!control.isOn)
        control.setOn(true, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(await eventually { model.translatedLibrariesOn })
    }

    @Test func theSwitchShowsTheChoiceItIsGiven() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true)
        model.translatedLibrariesOn = false
        let controller = try await hosted(model, switches: 1, in: lease)
        #expect(try #require(switches(in: controller.view).first).isOn == false)
    }

    @Test func whileTheNextStartRunsOnTheJitTheRowWorksAsItDoesOnGadgets() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, driver) = fixture(carried: true)
        // A debugger prepared the memory for the guest: the next start runs on it.
        await makeJitActive(model, driver)
        #expect(model.jitStatus.state == .active)
        let controller = try await hosted(model, switches: 1, in: lease)
        let control = try #require(switches(in: controller.view).first)
        #expect(control.isEnabled)
        #expect(control.isOn)
        // VoiceOver hears the title and then the note, as the label and so with
        // hints off, and nothing is left to a hint that would repeat it; it is
        // the note the row has with the JIT off.
        let note = "AOT, Translated system libraries run faster. Turn off only to troubleshoot."
        let row = await aotRow(in: controller.view, expecting: note)
        #expect(Set(row.compactMap(\.accessibilityLabel)) == [note], "\(row.map(\.accessibilityLabel))")
        #expect(row.allSatisfy { ($0.accessibilityHint ?? "").isEmpty }, "the note is also a hint")
        #expect(!labels(in: controller.view).contains { $0.contains("Not used") })

        // The switch turns the libraries off and on for the next start, on the JIT.
        control.setOn(false, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(await eventually { !model.translatedLibrariesOn })
        #expect(model.jitStatus.state == .active, "the AOT switch changed the JIT")
        #expect(!model.translatedLibrariesStart().statesRelease)
        control.setOn(true, animated: false)
        control.sendActions(for: .valueChanged)
        #expect(await eventually { model.translatedLibrariesOn })

        // The JIT off, or no debugger to prepare it: the same row.
        model.jit.region = .unprepared
        #expect(model.jitStatus.state == .off)
        #expect(await eventually { switches(in: controller.view).first?.isEnabled == true })
        let again = await aotRow(in: controller.view, expecting: note)
        #expect(Set(again.compactMap(\.accessibilityLabel)) == [note], "\(again.map(\.accessibilityLabel))")
    }

    /// The accessibility labels under `view`, in the order the nodes come.
    private func labels(in view: UIView) -> [String] {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return nodes(in: view).compactMap(\.accessibilityLabel)
    }

    @Test func performanceIsOneHeadingOverThreeGroupsEachWithItsNote() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, driver) = fixture(carried: true, highRefresh: true)
        await makeJitActive(model, driver)
        let controller = try await hosted(model, switches: 2, in: lease)
        #expect(await eventually { labels(in: controller.view).contains("JIT is on") })
        let all = labels(in: controller.view)
        #expect(all.filter { $0 == "Performance" }.count == 1, "one heading: \(all)")
        // Voice Control matches the names as they are on the screen.
        let rows = nodes(in: controller.view)
        let refreshRow = try #require(rows.first { ($0.accessibilityLabel ?? "").hasSuffix(", 120 Hz") })
        let aotRow = try #require(rows.first { ($0.accessibilityLabel ?? "").hasPrefix("AOT, ") })
        #expect(refreshRow.accessibilityUserInputLabels == ["120 Hz"], "\(String(describing: refreshRow.accessibilityUserInputLabels))")
        #expect(aotRow.accessibilityUserInputLabels == ["AOT"], "\(String(describing: aotRow.accessibilityUserInputLabels))")
        // With the 120 Hz group there, its note is drawn (a loose line while VoiceOver is off).
        #expect(all.contains(HighRefreshWords.note), "\(all)")
        // The JIT group's note is drawn whatever the state.
        #expect(all.contains(JitStatusLook.experimentalNote), "\(all)")
        let header = try #require(all.firstIndex(of: "Performance"), "\(all)")
        let refresh = try #require(all.firstIndex { $0.hasSuffix(", 120 Hz") }, "\(all)")
        let aot = try #require(all.firstIndex { $0.hasPrefix("AOT, ") }, "\(all)")
        let jit = try #require(all.firstIndex(of: "JIT is on"), "\(all)")
        #expect(header < refresh && refresh < aot && aot < jit, "heading, 120 Hz, AOT, JIT: \(all)")
        // The two switches are in two panels: more than a row apart.
        let frames = switches(in: controller.view).map { $0.convert($0.bounds, to: controller.view) }
        #expect(frames[1].minY - frames[0].maxY > 40, "\(frames)")
    }

    @Test func onASixtyHertzScreenThereIsNoHundredAndTwentyHertzGroupOrNote() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = fixture(carried: true)
        let controller = try await hosted(model, switches: 1, in: lease)
        #expect(await eventually { labels(in: controller.view).contains { $0.hasPrefix("AOT, ") } })
        let all = labels(in: controller.view)
        #expect(!all.contains(HighRefreshWords.note), "the 120 Hz note is there on a 60 Hz screen: \(all)")
        #expect(!all.contains { $0.contains("120 Hz") }, "the 120 Hz group is there on a 60 Hz screen: \(all)")
    }

    @Test func theJitStatusFollowsTheDebuggerWhileTheAotRowStaysAsItIs() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, driver) = fixture(carried: true)
        let controller = try await hosted(model, switches: 1, in: lease)
        #expect(await eventually { labels(in: controller.view).contains { $0.hasPrefix("JIT is off") } })
        let note = "AOT, Translated system libraries run faster. Turn off only to troubleshoot."
        #expect(Set(await aotRow(in: controller.view, expecting: note).compactMap(\.accessibilityLabel)) == [note])
        await makeJitActive(model, driver)
        #expect(await eventually { labels(in: controller.view).contains("JIT is on") })
        #expect(Set(await aotRow(in: controller.view, expecting: note).compactMap(\.accessibilityLabel)) == [note])
    }

    @Test func aStartThatCouldNotUseTheJitLeavesTheLibrariesChoiceAlone() {
        let (model, driver) = fixture(carried: true)
        driver.debuggerAttached = true
        model.jit.region = .prepared
        #expect(model.translatedLibrariesStart().word == .on)
        // A debugger that failed, and the guest changed after it prepared: the
        // choice of the libraries is what it was.
        model.jit.region = .failed
        #expect(model.jitStatus.state == .failed)
        #expect(model.translatedLibrariesStart().word == .on)
        model.jit.region = .unprepared
        #expect(model.translatedLibrariesStart().word == .on)
    }

    @Test func theBootRequestKeepsTheReleaseOutOnlyWhileTheSwitchIsOffInABuildThatCarriesIt() {
        func field(_ model: AppModel?) -> UInt32 {
            LiveRuntime.aotDisabled(for: LiveRuntime.translatedLibrariesStart(of: model))
        }
        let (carried, _) = fixture(carried: true)
        #expect(field(carried) == 0)
        carried.setTranslatedLibraries(false)
        #expect(field(carried) == 1)
        // Both engines use them: the JIT being on leaves the choice as it is.
        carried.jit.region = .prepared
        #expect(field(carried) == 1)
        carried.setTranslatedLibraries(true)
        #expect(field(carried) == 0)
        // A build without the framework launches as it always did, and so does
        // a start with no model.
        let (bare, _) = fixture(carried: false)
        bare.setTranslatedLibraries(false)
        #expect(field(bare) == 0)
        #expect(field(nil) == 0)
    }

    @Test func theLineUnderTheTitleIsTheNote() {
        #expect(TranslatedLibrariesWords.title == "AOT")
        #expect(
            TranslatedLibrariesWords.note == "Translated system libraries run faster. Turn off only to troubleshoot.")
    }

    @Test func aStartStatesTheReleaseOnlyWhileTheSwitchIsOnInABuildThatCarriesIt() {
        let (carried, _) = fixture(carried: true)
        #expect(carried.translatedLibrariesStart().statesRelease)
        #expect(carried.translatedLibrariesStart().word == .on)
        carried.setTranslatedLibraries(false)
        #expect(!carried.translatedLibrariesStart().statesRelease)
        #expect(carried.translatedLibrariesStart().word == .off)

        // A build without the framework launches as it always did.
        let (bare, _) = fixture(carried: false)
        bare.setTranslatedLibraries(false)
        #expect(bare.translatedLibrariesStart().statesRelease)
        #expect(bare.translatedLibrariesStart().word == .unavailable)
    }
}
