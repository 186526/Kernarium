// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// A defaults database of its own for one test, removed after it.
private func withDefaults<Result>(_ body: (UserDefaults) throws -> Result) rethrows -> Result {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("andarium-jit-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = directory.appendingPathComponent("defaults").path
    let defaults = UserDefaults(suiteName: name)!
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: directory)
    }
    return try body(defaults)
}

/// What a launch says about the engine: `ANDARIUM_JIT` first, then the
/// runtime's own engine selection, and nothing for a person's launch.
struct JitLaunchPolicyTests {
    @Test func theJitSettingStatesThePolicyOrNothing() {
        #expect(JitLaunchPolicy.stated(in: ["ANDARIUM_JIT": "1"]) == .requireJit)
        #expect(JitLaunchPolicy.stated(in: ["ANDARIUM_JIT": "0"]) == .forceGadgets)
        #expect(JitLaunchPolicy.stated(in: ["ANDARIUM_JIT": "yes"]) == nil)
        #expect(JitLaunchPolicy.stated(in: [:]) == nil)
    }

    @Test func aPersonsLaunchFollowsTheDebugger() {
        #expect(JitLaunchPolicy.launch(in: [:]) == .automatic)
        #expect(JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "yes"]) == .automatic)
        #expect(JitLaunchPolicy.launch(in: ["KERNARIUM_EXECUTION_ENGINE": "auto"]) == .automatic)
        #expect(JitLaunchPolicy.launch(in: ["KERNARIUM_EXECUTION_ENGINE": "jit"]) == .automatic)
    }

    @Test func aHarnessKeepsItsEngine() {
        #expect(JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "0"]) == .forceGadgets)
        #expect(JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "1"]) == .requireJit)
        // The runtime's own selection of the gadgets keeps the run off the JIT
        // when the launch says nothing of ANDARIUM_JIT.
        #expect(JitLaunchPolicy.launch(in: ["KERNARIUM_EXECUTION_ENGINE": "gadgets"]) == .forceGadgets)
    }

    /// A gadgets statement by either setting wins: the run keeps the gadgets,
    /// and a launch that required the JIT still logs that it ran without it.
    @Test func aGadgetsStatementByEitherSettingWins() {
        #expect(
            JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "1", "KERNARIUM_EXECUTION_ENGINE": "gadgets"])
                == .requireJitBeatenByGadgets)
        #expect(
            JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "0", "KERNARIUM_EXECUTION_ENGINE": "jit"]) == .forceGadgets)
        #expect(
            JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "0", "KERNARIUM_EXECUTION_ENGINE": "auto"]) == .forceGadgets)
        #expect(
            JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "1", "KERNARIUM_EXECUTION_ENGINE": "jit"]) == .requireJit)
        #expect(
            JitLaunchPolicy.launch(in: ["ANDARIUM_JIT": "1", "KERNARIUM_EXECUTION_ENGINE": "auto"]) == .requireJit)
    }

    /// A start states the engine it runs on to the runtime, either way, and
    /// the start record names the same one.
    @Test func aStartStatesTheEngineItRunsOnAsTheRecordNamesIt() {
        #expect(StartEngine(jit: true) == .jit)
        #expect(StartEngine(jit: false) == .gadgets)
        #expect(StartEngine.jit.record == .jit)
        #expect(StartEngine.gadgets.record == .gadgets)
        // KERNARIUM_RUNTIME_ENGINE_JIT and _GADGETS; zero would state nothing.
        #expect(StartEngine.jit.statement == 1)
        #expect(StartEngine.gadgets.statement == 2)
    }

    @Test func theEngineSelectionAloneIsNoStatementOfTheJit() {
        // It does not mark the launch as a harness's for the release notes.
        #expect(JitLaunchPolicy.stated(in: ["KERNARIUM_EXECUTION_ENGINE": "gadgets"]) == nil)
    }
}

struct JitAnswerTests {
    @Test func theRuntimeValuesMapToTheirAnswers() {
        #expect(JitAnswer(runtimeValue: 0) == .ready)
        #expect(JitAnswer(runtimeValue: 1) == .unsupported)
        #expect(JitAnswer(runtimeValue: 2) == .noDebugger)
        #expect(JitAnswer(runtimeValue: 3) == .failed)
        #expect(JitAnswer(runtimeValue: 4) == .otherSettings)
        #expect(JitAnswer(runtimeValue: 5) == .disabled)
        // An answer a later runtime adds is a failure, never a ready JIT.
        #expect(JitAnswer(runtimeValue: 6) == .failed)
        #expect(JitAnswer(runtimeValue: -1) == .failed)
    }

    /// The benchmark tooling reads the line a run that required the JIT logs
    /// (`tests/perf/run_ios_device_android.py`).
    @Test func onlyAFallBackHasALogLine() {
        #expect(JitAnswer.ready.fallbackLog == nil)
        #expect(JitAnswer.disabled.fallbackLog == "Started without JIT: the launch keeps the gadget engine.")
        #expect(JitAnswer.noDebugger.fallbackLog == "Started without JIT: StikDebug is not connected.")
        #expect(JitAnswer.failed.fallbackLog == "Started without JIT: StikDebug could not prepare it.")
        for answer in [JitAnswer.otherSettings, .unsupported] {
            #expect(answer.fallbackLog?.hasPrefix("Started without JIT: ") == true)
        }
    }
}

/// Which hosts offer the JIT at all: an iPhone or an iPad device. The
/// Simulator, the iPad app on a Mac and on a Vision Pro show no row and ask no
/// debugger anything.
struct JitAvailabilityTests {
    @Test func onlyADeviceBuildOnAnIPhoneOrIPadOffersIt() {
        let iPad = IPadAppHost(isiOSAppOnMac: false, isiOSAppOnVision: false)
        let mac = IPadAppHost(isiOSAppOnMac: true, isiOSAppOnVision: false)
        let vision = IPadAppHost(isiOSAppOnMac: false, isiOSAppOnVision: true)
        #expect(JitStatus.available(simulator: false, host: iPad))
        #expect(!JitStatus.available(simulator: false, host: mac))
        #expect(!JitStatus.available(simulator: false, host: vision))
        // The Simulator, whatever it says it runs on.
        for host in [iPad, mac, vision] {
            #expect(!JitStatus.available(simulator: true, host: host))
        }
    }

    @Test func aVisionProThatTheSystemDoesNotAnswerForIsToldByItsHardware() {
        let vision = IPadAppHost(isiOSAppOnMac: false, visionAnswer: nil, machine: "RealityDevice14,1")
        #expect(!JitStatus.available(simulator: false, host: vision))
    }
}

/// Whether an attached debugger is asked at all: a debugger that does not
/// serve the request would stop every thread at the breakpoint.
struct JitDebuggerGateTests {
    @Test func aDebugBuildAsksOnlyWhenTheLaunchSaysADebuggerServes() {
        #expect(JitDebugger.serves(in: ["ANDARIUM_JIT_DEBUGGER": "1"], debugBuild: true))
        let others: [[String: String]] = [
            [:], ["ANDARIUM_JIT_DEBUGGER": "0"], ["ANDARIUM_JIT_DEBUGGER": "yes"], ["ANDARIUM_JIT_DEBUGGER": ""],
        ]
        for environment in others {
            #expect(!JitDebugger.serves(in: environment, debugBuild: true), "\(environment)")
        }
    }

    @Test func aReleaseBuildAsksUnlessTheLaunchSaysNo() {
        #expect(JitDebugger.serves(in: [:], debugBuild: false))
        #expect(JitDebugger.serves(in: ["ANDARIUM_JIT_DEBUGGER": "1"], debugBuild: false))
        #expect(JitDebugger.serves(in: ["ANDARIUM_JIT_DEBUGGER": "yes"], debugBuild: false))
        // A developer who runs a Release build under Xcode says so.
        #expect(!JitDebugger.serves(in: ["ANDARIUM_JIT_DEBUGGER": "0"], debugBuild: false))
    }

    @Test func theGateReadsTheEnvironmentItWasGiven() {
        #if DEBUG
        #expect(JitDebugger(environment: ["ANDARIUM_JIT_DEBUGGER": "1"]).serves)
        #expect(!JitDebugger(environment: [:]).serves)
        #else
        #expect(JitDebugger(environment: [:]).serves)
        #expect(!JitDebugger(environment: ["ANDARIUM_JIT_DEBUGGER": "0"]).serves)
        #endif
    }

    @Test func withoutAServingDebuggerNoRequestReachesTheRuntime() async {
        // Neither a request to prepare nor one to detach: the gate says no.
        #if DEBUG
        let closed = JitDebugger(environment: [:])
        #else
        let closed = JitDebugger(environment: ["ANDARIUM_JIT_DEBUGGER": "0"])
        #endif
        let shape = JitShape(memoryMiB: 4096, processorCount: 4)
        #expect(!closed.attached())
        #expect(await closed.prepare(wanted: true, shape: shape, flavor: 1) == .noDebugger)
        #expect(await closed.prepare(wanted: false, shape: shape, flavor: 1) == .disabled)
    }

    @Test func withNoRuntimeLoadedNothingFitsAndNothingIsAsked() {
        // The query neither loads a runtime nor reaches a debugger.
        #expect(!JitDebugger(environment: [:]).memoryFits(JitShape(memoryMiB: 4096, processorCount: 4)))
    }
}

/// The value the switch of earlier versions stored.
struct RetiredJitSwitchTests {
    @Test func aPersonsLaunchRemovesTheStoredValue() {
        withDefaults { defaults in
            defaults.set(true, forKey: RetiredJitSwitch.key)
            defaults.set(true, forKey: "andarium.unrelated")
            RetiredJitSwitch(defaults: defaults).remove()
            #expect(defaults.object(forKey: RetiredJitSwitch.key) == nil)
            #expect(defaults.bool(forKey: "andarium.unrelated"))
            // Once is enough: a second launch finds nothing.
            RetiredJitSwitch(defaults: defaults).remove()
            #expect(defaults.object(forKey: RetiredJitSwitch.key) == nil)
        }
    }

    @Test func theKeyIsTheOneEarlierVersionsWrote() {
        #expect(RetiredJitSwitch.key == "andarium.jit")
        #expect(RetiredJitSwitch.key != StatsPreference.key)
    }
}

/// Every transition of the one value that says where the JIT stands.
struct JitStatusTests {
    private let guest = JitShape(memoryMiB: 4096, processorCount: 4)
    private let standard = JitShape(memoryMiB: 1536, processorCount: 6)

    /// A device build with a guest and what is read as given.
    private func status(
        _ policy: JitLaunchPolicy = .automatic, attached: Bool = false, fits: Bool = false
    ) -> JitStatus {
        var status = JitStatus(available: true, policy: policy)
        status.read(debuggerAttached: attached, guest: guest, memoryFitsGuest: fits)
        return status
    }

    // MARK: The five states

    @Test func withNothingAttachedItIsOff() {
        let status = status()
        #expect(status.state == .off)
        #expect(!status.nextStartUsesJit)
        #expect(status.request(for: guest) == nil)
    }

    @Test func aDebuggerThatIsAttachedMeansPreparingAtOnce() {
        let status = status(attached: true)
        #expect(status.state == .preparing)
        #expect(!status.nextStartUsesJit)
        #expect(status.request(for: guest) == .prepare(guest))
    }

    @Test func theRequestAsksForTheGuestItWasGiven() {
        let status = status(attached: true)
        #expect(status.request(for: standard) == .prepare(standard))
    }

    @Test func aRequestUnderWayIsPreparingAndIsNotAskedAgain() {
        var status = status(attached: true)
        status.began(.prepare(guest))
        #expect(status.region == .preparing(guest))
        #expect(status.state == .preparing)
        #expect(status.request(for: guest) == nil)
        // Even when the debugger reads as gone, the request is still under way.
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        #expect(status.state == .preparing)
    }

    @Test func aReadyAnswerMakesItActiveWhileTheGuestFits() {
        var status = status(attached: true)
        let request = JitRequest.prepare(guest)
        status.began(request)
        status.ended(request, with: .ready)
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: true)
        #expect(status.region == .prepared)
        #expect(status.state == .active)
        #expect(status.nextStartUsesJit)
    }

    @Test func aGuestThatNoLongerFitsNeedsTheApplicationToBeOpenedAgain() {
        var status = status(attached: false, fits: true)
        status.region = .prepared
        #expect(status.state == .active)
        // The CPU or memory changed after the memory was prepared.
        let changed = JitShape(memoryMiB: 4096, processorCount: 6)
        status.read(debuggerAttached: false, guest: changed, memoryFitsGuest: false)
        #expect(status.state == .needsReopen)
        #expect(!status.nextStartUsesJit)
        // A debugger that attaches now does not help: the memory is prepared once.
        status.read(debuggerAttached: true, guest: changed, memoryFitsGuest: false)
        #expect(status.state == .needsReopen)
        #expect(status.request(for: guest) == nil)
        // Put back, and the same memory serves again.
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: true)
        #expect(status.state == .active)
    }

    @Test func aMemoryOfAnotherShapeIsPreparedAndNeedsReopen() {
        var status = status(attached: true)
        let request = JitRequest.prepare(guest)
        status.began(request)
        status.ended(request, with: .otherSettings)
        #expect(status.region == .prepared)
        #expect(status.state == .needsReopen)
    }

    @Test func aDebuggerThatDidNotPrepareItIsFailedForTheProcess() {
        for answer in [JitAnswer.failed, .unsupported] {
            var status = status(attached: true)
            let request = JitRequest.prepare(guest)
            status.began(request)
            status.ended(request, with: answer)
            #expect(status.region == .failed, "\(answer)")
            #expect(status.state == .failed, "\(answer)")
            #expect(!status.nextStartUsesJit)
            // One attempt: a debugger that attaches again is not asked again.
            status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
            #expect(status.request(for: guest) == nil, "\(answer)")
            #expect(status.state == .failed, "\(answer)")
        }
    }

    @Test func aDebuggerThatLeftBeforeItServedIsOffAndTheNextOneIsAskedAgain() {
        var status = status(attached: true)
        let request = JitRequest.prepare(guest)
        status.began(request)
        status.ended(request, with: .noDebugger)
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        #expect(status.region == .unprepared)
        #expect(status.state == .off)
        // The memory was given back and nothing was spent: another debugger is served.
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
        #expect(status.state == .preparing)
        #expect(status.request(for: guest) == .prepare(guest))
    }

    // MARK: The build and the launch

    @Test func aBuildWithoutTheJitIsOffAndAsksNothing() {
        var status = JitStatus(available: false)
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: true)
        status.region = .prepared
        #expect(status.state == .off)
        #expect(!status.nextStartUsesJit)
        #expect(status.request(for: guest) == nil)
        // Where the JIT is not offered, that is the reason a start ran without it.
        #expect(status.fallbackWhenNotUsed == .unsupported)
        #expect(status.fallbackLogWhenNotUsed == nil)
    }

    @Test func aLaunchThatKeepsTheGadgetsIsOffWhateverIsAttachedOrPrepared() {
        var status = status(.forceGadgets, attached: true, fits: true)
        #expect(status.state == .off)
        status.region = .prepared
        #expect(status.state == .off)
        #expect(!status.nextStartUsesJit)
        // The launch asked for the gadgets: that is the reason, and an ordinary
        // launch that keeps them says nothing of it.
        #expect(status.fallbackWhenNotUsed == .disabled)
        #expect(status.fallbackLogWhenNotUsed == nil)
    }

    /// A debugger told to leave for a launch that keeps the gadgets is told
    /// again when another one attaches later: the detach is per attachment.
    @Test func aDebuggerThatAttachesLaterIsToldToLeaveToo() {
        var status = status(.forceGadgets, attached: true)
        #expect(status.request(for: guest) == .detach)
        status.began(.detach)
        #expect(status.request(for: guest) == nil)
        // The first one left; a second attaches.
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        #expect(status.request(for: guest) == nil)
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
        #expect(status.request(for: guest) == .detach)
    }

    /// A second helper that attached before any read saw the first one go is
    /// told to leave too; a debugger that stays is asked once more, not on and
    /// on.
    @Test func aSecondHelperThatAttachedBeforeTheAnswerWasReadIsToldToLeaveToo() {
        var status = status(.forceGadgets, attached: true)
        status.began(.detach)
        status.ended(.detach, with: .disabled)
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
        #expect(status.request(for: guest) == .detach)
        status.began(.detach)
        status.ended(.detach, with: .disabled)
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
        #expect(status.request(for: guest) == nil)
        // A read that saw it go starts over with the next attachment.
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        status.read(debuggerAttached: true, guest: guest, memoryFitsGuest: false)
        #expect(status.request(for: guest) == .detach)
    }

    /// A launch that required the JIT and keeps the gadgets for an engine
    /// setting, or runs where the JIT is not offered, says why it ran without.
    @Test func aRequiredJitThatCannotRunSaysWhy() {
        #expect(
            status(.requireJitBeatenByGadgets).fallbackLogWhenNotUsed
                == "Started without JIT: the launch keeps the gadget engine.")
        var unavailable = JitStatus(available: false, policy: .requireJit)
        unavailable.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        #expect(unavailable.fallbackLogWhenNotUsed == "Started without JIT: this copy of Andarium cannot use it.")
        // An ordinary launch says nothing where the JIT is not offered.
        #expect(JitStatus(available: false).fallbackLogWhenNotUsed == nil)
    }

    @Test func aLaunchThatKeepsTheGadgetsTellsADebuggerToLeaveOnce() {
        var status = status(.forceGadgets, attached: true)
        #expect(status.request(for: guest) == .detach)
        status.began(.detach)
        #expect(status.request(for: guest) == nil)
        status.ended(.detach, with: .disabled)
        // Nothing prepared, nothing spent.
        #expect(status.region == .unprepared)
        #expect(status.state == .off)
        // And nobody to tell when none is attached.
        let unattached = self.status(.forceGadgets, attached: false)
        #expect(unattached.request(for: guest) == nil)
    }

    @Test func aLaunchThatRequiresTheJitFollowsTheDebuggerLikeAPersonsLaunch() {
        for policy in [JitLaunchPolicy.automatic, .requireJit] {
            #expect(status(policy).state == .off)
            #expect(status(policy, attached: true).state == .preparing)
            #expect(status(policy, attached: true).request(for: guest) == .prepare(guest))
            var prepared = status(policy, fits: true)
            prepared.region = .prepared
            #expect(prepared.state == .active)
        }
    }

    // MARK: Why a start did not use it

    @Test func theReasonAStartRanOnGadgetsIsWhatTheStateSays() {
        var status = status(fits: true)
        status.region = .prepared
        #expect(status.fallbackWhenNotUsed == nil)
        status.read(debuggerAttached: false, guest: guest, memoryFitsGuest: false)
        #expect(status.fallbackWhenNotUsed == .otherSettings)
        status.region = .failed
        #expect(status.fallbackWhenNotUsed == .failed)
        status.region = .unprepared
        #expect(status.fallbackWhenNotUsed == .noDebugger)
        // Every reason is a line the benchmark tooling can read.
        for reason in [JitAnswer.otherSettings, .failed, .noDebugger] {
            #expect(reason.fallbackLog?.hasPrefix("Started without JIT: ") == true)
        }
    }

    @Test func onlyALaunchThatRequiresTheJitLogsAFallBack() {
        // A person's launch that runs on gadgets for want of a debugger is no
        // fall-back: it logs nothing.
        #expect(status(.automatic).fallbackLogWhenNotUsed == nil)
        #expect(status(.forceGadgets).fallbackLogWhenNotUsed == nil)
        #expect(status(.requireJit).fallbackLogWhenNotUsed == "Started without JIT: StikDebug is not connected.")
        // Nothing to say when the start used the JIT.
        var prepared = status(.requireJit, fits: true)
        prepared.region = .prepared
        #expect(prepared.fallbackLogWhenNotUsed == nil)
    }
}

/// What Home draws for each state: the design's looks, and the page the rows
/// with a step open.
struct JitStatusLookTests {
    @Test func everyStateHasItsOwnLook() {
        let states: [JitStatus.State] = [.off, .preparing, .active, .needsReopen, .failed]
        for state in states {
            // The status maps to the look of its state, one to one.
            let look = state.look
            #expect(!look.title.isEmpty)
        }
        #expect(JitStatus.State.active.look.title == "JIT is on")
        #expect(JitStatus.State.preparing.look.title == "Preparing JIT")
        for state in [JitStatus.State.off, .needsReopen, .failed] {
            #expect(state.look.title == "JIT is off", "\(state)")
        }
    }

    @Test func onlyTheStatesThatCanBeMendedHaveAStepAndOpenThePage() {
        for state in [JitStatus.State.off, .needsReopen, .failed] {
            #expect(state.look.step != nil, "\(state)")
            #expect(state.look.opensGuide, "\(state)")
        }
        for state in [JitStatus.State.preparing, .active] {
            #expect(state.look.step == nil, "\(state)")
            #expect(!state.look.opensGuide, "\(state)")
        }
        // Three different steps for the three that have one.
        let steps = [JitStatus.State.off, .needsReopen, .failed].compactMap { $0.look.step }
        #expect(Set(steps).count == 3)
    }

    @Test func theStepsThatTellWhatToOpenSayStikDebug() {
        #expect(JitStatus.State.off.look.step == "To use JIT, open Andarium from StikDebug.")
        #expect(JitStatus.State.needsReopen.look.step?.contains("StikDebug") == true)
        // "Universal script" is StikDebug's own name and stays English everywhere.
        #expect(JitStatus.State.failed.look.step?.contains("universal script") == true)
    }

    @Test func theRowOpensTheJitPageOfTheProjectsWiki() {
        #expect(JitStatusLook.guidePage == "wiki/JIT")
        #expect(JitStatusLook.guideURL == InfoSheet.projectURL.appending(path: "wiki/JIT"))
        // The page is a sibling of the sideloading page: the same wiki.
        let sideloading = EntitlementNotice.guideURL(in: InfoSheet.projectURL)
        #expect(JitStatusLook.guideURL.deletingLastPathComponent() == sideloading.deletingLastPathComponent())
    }

    @Test func aRowWithAStepIsReadAsOneElement() {
        let look = JitStatus.State.off.look
        #expect(look.spoken == "JIT is off, To use JIT, open Andarium from StikDebug.")
        #expect(JitStatus.State.active.look.spoken == "JIT is on")
    }
}

/// What the application asks of an attached debugger and when, and what a
/// start then does about it, against a stub that stands for the runtime.
@MainActor
struct JitModelTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )
    private var standard: JitShape {
        let fresh = Guest.fresh(on: host)
        return JitShape(memoryMiB: fresh.memoryMiB, processorCount: fresh.cores)
    }

    /// A device model, as opened from StikDebug unless told otherwise.
    private func model(
        guest: Bool = true, policy: JitLaunchPolicy = .automatic, attached: Bool = true, available: Bool = true
    ) -> (AppModel, StubDriver) {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages",
            appVersion: "1")
        let model = AppModel(
            guest: guest ? Guest.fresh(on: host) : nil, host: host, system: system, capabilities: .device,
            createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        driver.debuggerAttached = attached
        model.driver = driver
        model.jit = JitStatus(available: available, policy: policy)
        return (model, driver)
    }

    // MARK: Launch

    @Test func openedFromStikDebugTheMemoryIsPreparedAtOnceForTheGuest() async {
        let (model, driver) = model()
        model.prepareJitIfAttached(standard: standard)
        #expect(model.jitStatus.state == .preparing)
        await model.waitForJit()
        #expect(driver.jitAsked.count == 1)
        #expect(driver.jitAsked.first?.wanted == true)
        #expect(driver.jitAsked.first?.shape == standard)
        // The debugger has left; the memory stays prepared for this guest.
        #expect(model.jitStatus.state == .active)
        #expect(model.jitStatus.nextStartUsesJit)
    }

    @Test func openedWithNothingAttachedNothingIsAskedAndTheStateIsOff() async {
        let (model, driver) = model(attached: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.isEmpty)
        #expect(model.jitStatus.state == .off)
    }

    @Test func withoutAGuestTheMemoryIsPreparedForTheOneCreateOffers() async {
        let (model, driver) = model(guest: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.first?.shape == standard)
        // A guest made as offered finds it ready; another needs a new process.
        model.guest = Guest.fresh(on: host)
        #expect(model.jitStatus.state == .active)
        model.guest?.memoryMiB -= 512
        #expect(model.jitStatus.state == .needsReopen)
    }

    @Test func aGuestTheLaunchIsAboutToMakeIsTheOneThatIsPreparedFor() async {
        let (model, driver) = model()
        let other = JitShape(memoryMiB: 1024, processorCount: 2)
        model.prepareJitIfAttached(standard: other, replacingGuest: true)
        await model.waitForJit()
        #expect(driver.jitAsked.first?.shape == other)
    }

    @Test func aBuildWithoutTheJitAsksNothingAtAnyTime() async {
        let (model, driver) = model(available: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        model.applicationActive = false
        model.applicationActive = true
        _ = await model.startOnJit(standard)
        #expect(driver.jitAsked.isEmpty)
        #expect(model.jitStatus.state == .off)
    }

    // MARK: Attached later

    @Test func aDebuggerAttachedWhileAndariumWasAwayIsServedWhenItBecomesActiveWithHomeShowing() async {
        let (model, driver) = model(attached: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.isEmpty)
        // StikDebug attaches to the running process, and the person comes back.
        model.applicationActive = false
        driver.debuggerAttached = true
        model.applicationActive = true
        await model.waitForJit()
        #expect(driver.jitAsked.count == 1)
        #expect(model.jitStatus.state == .active)
    }

    @Test func aDebuggerAttachedWhileTheGuestRunsWaitsForHome() async {
        let (model, driver) = model(attached: false)
        model.prepareJitIfAttached(standard: standard)
        model.phase = .running(.normal)
        model.applicationActive = false
        driver.debuggerAttached = true
        model.applicationActive = true
        await model.waitForJit()
        #expect(driver.jitAsked.isEmpty, "a request was made while the guest ran")
        // Home shows again with the debugger still attached: it is served then.
        model.phase = .home
        model.prepareJitIfAttached()
        await model.waitForJit()
        #expect(driver.jitAsked.count == 1)
        #expect(model.jitStatus.state == .active)
    }

    @Test func theRequestIsMadeOnceHoweverOftenHomeAsks() async {
        let (model, driver) = model()
        driver.holdsJit = true
        model.prepareJitIfAttached(standard: standard)
        await Task.yield()
        // Under way: another sign of Home asks nothing more.
        model.prepareJitIfAttached()
        model.applicationActive = false
        model.applicationActive = true
        #expect(driver.jitAsked.count == 1)
        driver.releaseJit()
        await model.waitForJit()
        // Prepared: it asks nothing more either.
        model.prepareJitIfAttached()
        driver.debuggerAttached = true
        model.prepareJitIfAttached()
        await model.waitForJit()
        #expect(driver.jitAsked.count == 1)
    }

    // MARK: Answers

    @Test func aDebuggerThatLeftBeforeItServedLeavesTheStateOffAndTheNextOneIsServed() async {
        let (model, driver) = model()
        driver.jitAnswer = .noDebugger
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        driver.debuggerAttached = false
        model.refreshJit()
        #expect(model.jitStatus.state == .off)
        // Another debugger attaches, and answers.
        driver.jitAnswer = .ready
        driver.debuggerAttached = true
        model.prepareJitIfAttached()
        await model.waitForJit()
        #expect(driver.jitAsked.count == 2)
        #expect(model.jitStatus.state == .active)
    }

    @Test func aDebuggerThatAnsweredAndFailedLeavesTheStateFailedForTheProcess() async {
        let (model, driver) = model()
        driver.jitAnswer = .failed
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(model.jitStatus.state == .failed)
        // Attached again, it is not asked again, and a start runs on gadgets.
        driver.debuggerAttached = true
        model.prepareJitIfAttached()
        model.applicationActive = false
        model.applicationActive = true
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.count == 1)
        #expect(model.jitStatus.state == .failed)
    }

    // MARK: A start

    @Test func aStartUsesTheMemoryPreparedBeforeWithoutAskingAgain() async {
        let (model, driver) = model()
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        let onJit = await model.startOnJit(standard)
        #expect(onJit)
        #expect(driver.jitAsked.count == 1)
        #expect(!model.preparingJit)
    }

    @Test func aDebuggerAttachedWithoutAnySignIsServedByTheStart() async {
        // Split View gives no didBecomeActive: the start catches it.
        let (model, driver) = model(attached: false)
        model.prepareJitIfAttached(standard: standard)
        driver.debuggerAttached = true
        let onJit = await model.startOnJit(standard)
        #expect(onJit)
        #expect(driver.jitAsked.count == 1)
        #expect(driver.jitAsked.first?.wanted == true)
    }

    @Test func aStartThatComesWhileTheRequestRunsWaitsForItAndSaysSo() async {
        let (model, driver) = model()
        driver.holdsJit = true
        model.prepareJitIfAttached(standard: standard)
        await Task.yield()
        #expect(driver.jitAsked.count == 1)

        let start = Task { await model.startOnJit(standard) }
        await Task.yield()
        #expect(model.preparingJit)
        driver.releaseJit()
        let onJit = await start.value
        #expect(onJit)
        // Only the first request reached the debugger.
        #expect(driver.jitAsked.count == 1)
        #expect(!model.preparingJit)
    }

    @Test func aStartWithNothingAttachedRunsOnGadgetsAndAsksNothing() async {
        let (model, driver) = model(attached: false)
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.isEmpty)
        #expect(model.jitStatus.state == .off)
    }

    // MARK: Start and the debugger that comes and goes

    /// The debugger attached while Home was open without a sign is asked when
    /// the start is accepted, before the layout and the disk work that come
    /// ahead of the runtime's own check can outlast it.
    @Test func aStartAsksTheAttachedDebuggerWhenItIsAccepted() async {
        let (model, driver) = model(attached: false)
        model.refreshPlan()
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.isEmpty)
        // The helper attaches with no change of foreground, and Start is tapped.
        driver.debuggerAttached = true
        model.start(.normal)
        await model.waitForJit()
        #expect(driver.jitAsked.count == 1, "the start did not ask the attached debugger")
        // The runtime's check later finds the memory prepared and asks nothing more.
        let onJit = await model.startOnJit(standard)
        #expect(onJit)
        #expect(driver.jitAsked.count == 1)
    }

    /// A start that joined a request which ended because its debugger had gone
    /// asks once more when another has attached meanwhile.
    @Test func aDebuggerThatAttachedWhileTheAnswerWasOnItsWayIsAskedOnce() async {
        let (model, driver) = model()
        driver.jitAnswersFirst = [.noDebugger]
        let onJit = await model.startOnJit(standard)
        #expect(driver.jitAsked.count == 2, "the second debugger was never asked")
        #expect(onJit)
        #expect(model.jitStatus.state == .active)
    }

    @Test func noOtherDebuggerMeansNoSecondRequest() async {
        let (model, driver) = model()
        driver.jitAnswersFirst = [.noDebugger]
        driver.onPrepareJit = { driver.debuggerAttached = false }
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.count == 1)
        #expect(model.jitStatus.state == .off)
    }

    @Test func theRetryIsOnceWhateverTheAnswersAre() async {
        let (model, driver) = model()
        driver.jitAnswer = .noDebugger
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.count == 2)
    }

    // MARK: Where the JIT is not offered

    @Test func whereTheJitIsNotOfferedTheAttachmentIsNeverRead() async {
        let (model, driver) = model(available: false)
        model.prepareJitIfAttached(standard: standard)
        model.applicationActive = false
        model.applicationActive = true
        model.refreshJit()
        _ = await model.startOnJit(standard)
        #expect(driver.attachmentReads == 0, "the process was probed where the JIT is not offered")
        #expect(driver.jitAsked.isEmpty)
        // The counter counts where it is offered.
        let (offered, offeredDriver) = self.model()
        offered.applicationActive = false
        offered.applicationActive = true
        #expect(offeredDriver.attachmentReads > 0)
    }

    @Test func aLaunchThatRequiresTheJitWhereItIsNotOfferedLogsTheFallBackOnce() async {
        let (model, _) = model(policy: .requireJit, available: false)
        var lines: [String] = []
        model.jitLog = { lines.append($0) }
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(lines == ["Started without JIT: this copy of Andarium cannot use it."])
        // An ordinary launch says nothing there.
        let (ordinary, _) = self.model(available: false)
        var ordinaryLines: [String] = []
        ordinary.jitLog = { ordinaryLines.append($0) }
        _ = await ordinary.startOnJit(standard)
        #expect(ordinaryLines.isEmpty)
    }

    @Test func aRequiredJitBeatenByTheGadgetsRunsThemAndSaysWhy() async {
        let (model, driver) = model(policy: .requireJitBeatenByGadgets)
        var lines: [String] = []
        model.jitLog = { lines.append($0) }
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(lines == ["Started without JIT: the launch keeps the gadget engine."])
        // The attached helper was told to leave, and nothing was prepared.
        #expect(driver.jitAsked.map(\.wanted) == [false])
    }

    /// The helper that was told to leave left, and another attached before the
    /// application read the answer: it is told to leave too.
    @Test func aSecondHelperThatAttachesBeforeTheAnswerIsProcessedIsToldToLeaveToo() async {
        let (model, driver) = model(policy: .forceGadgets)
        driver.afterPrepareJit = { driver.debuggerAttached = true }
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        // The application never read the first helper gone.
        #expect(driver.jitAsked.map(\.wanted) == [false])
        #expect(driver.debuggerAttached)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.map(\.wanted) == [false, false])
        #expect(!driver.debuggerAttached)
        // Nothing is asked once nothing is attached.
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.count == 2)
    }

    // MARK: One engine decision for every launch

    /// What a start comes to: the engine its record names, the value the
    /// runtime is stated (`use_jit`), and the lines about a fall-back.
    private struct Outcome {
        var record: StartRecord.Engine
        var statement: UInt32
        var lines: Int
    }
    private static let onJit = Outcome(record: .jit, statement: 1, lines: 0)
    private static let onGadgets = Outcome(record: .gadgets, statement: 2, lines: 0)
    private static let onGadgetsWithALine = Outcome(record: .gadgets, statement: 2, lines: 1)

    /// The nine launches the two settings can state, and what a start does in
    /// each: with the JIT prepared for its guest, with nothing prepared and no
    /// debugger, and on a host that does not offer the JIT.
    private static let launches: [(jit: String?, engine: String?, prepared: Outcome, cold: Outcome, notOffered: Outcome)] = [
        (nil, nil, onJit, onGadgets, onGadgets),
        (nil, "gadgets", onGadgets, onGadgets, onGadgets),
        (nil, "jit", onJit, onGadgets, onGadgets),
        ("0", nil, onGadgets, onGadgets, onGadgets),
        ("0", "gadgets", onGadgets, onGadgets, onGadgets),
        ("0", "jit", onGadgets, onGadgets, onGadgets),
        ("1", nil, onJit, onGadgetsWithALine, onGadgetsWithALine),
        ("1", "gadgets", onGadgetsWithALine, onGadgetsWithALine, onGadgetsWithALine),
        ("1", "jit", onJit, onGadgetsWithALine, onGadgetsWithALine),
    ]

    /// What the runtime and the emulator do with the engine a start states
    /// (Kernarium/Runtime/KernariumEngine.hpp): a request that states one
    /// starts from the gadgets and takes the JIT only when its memory is ready,
    /// and one that states nothing takes `KERNARIUM_EXECUTION_ENGINE`; the
    /// emulator refuses the JIT where no memory was prepared (nil).
    private func runtimeEngine(statement: UInt32, preparedMemory: Bool, environment: String?) -> StartRecord.Engine? {
        let jit = statement == 0 ? environment == "jit" : statement == 1 && preparedMemory
        if jit, !preparedMemory { return nil }
        return jit ? .jit : .gadgets
    }

    @Test func everyLaunchStatesTheEngineItsStartRunsOnAndBoots() async {
        for row in Self.launches {
            var environment: [String: String] = [:]
            if let jit = row.jit { environment["ANDARIUM_JIT"] = jit }
            if let engine = row.engine { environment["KERNARIUM_EXECUTION_ENGINE"] = engine }
            let policy = JitLaunchPolicy.launch(in: environment)
            let cells = [
                ("prepared", true, true, row.prepared), ("cold", false, true, row.cold),
                ("not offered", true, false, row.notOffered), ("not offered, cold", false, false, row.notOffered),
            ]
            for (column, attached, available, expected) in cells {
                let label = "ANDARIUM_JIT=\(row.jit ?? "unset") KERNARIUM_EXECUTION_ENGINE=\(row.engine ?? "unset"), \(column)"
                let (model, _) = model(policy: policy, attached: attached, available: available)
                var lines: [String] = []
                model.jitLog = { lines.append($0) }
                let onJit = await model.startOnJit(standard)
                let engine = StartEngine(jit: onJit)
                #expect(engine.record == expected.record, "the record names the wrong engine: \(label)")
                #expect(engine.statement == expected.statement, "the runtime is stated the wrong engine: \(label)")
                #expect(lines.count == expected.lines, "\(lines.count) fall-back lines: \(label)")
                // The start boots, on the engine the record names.
                let ran = runtimeEngine(
                    statement: engine.statement, preparedMemory: model.jit.region == .prepared, environment: row.engine)
                #expect(ran == expected.record, "the start is refused or runs another engine: \(label)")
            }
        }
    }

    @Test func aGuestChangedAfterThePreparationBootsOnGadgetsAndSaysToReopen() async {
        let (model, driver) = model()
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        model.guest?.cores += 1
        #expect(model.jitStatus.state == .needsReopen)
        let changed = JitShape(memoryMiB: standard.memoryMiB, processorCount: standard.processorCount + 1)
        let onJit = await model.startOnJit(changed)
        #expect(!onJit)
        // The debugger had left: the start did not ask again.
        #expect(driver.jitAsked.count == 1)
        #expect(model.jitStatus.state == .needsReopen)
    }

    /// Setting the CPU and memory back to what the memory was prepared for
    /// clears the row, however the start in between ended: the status is read
    /// from the prepared memory and the guest each time, and no record of the
    /// start that fell back stays on Home.
    @Test func settingTheValuesBackAfterAFallBackAndAPowerOffReturnsToActive() async {
        let (model, driver) = model()
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(model.jitStatus.state == .active)
        // The CPU is changed, and the start that follows runs on gadgets.
        model.guest?.cores += 1
        let changed = JitShape(memoryMiB: standard.memoryMiB, processorCount: standard.processorCount + 1)
        model.phase = .running(.normal)
        let onJit = await model.startOnJit(changed)
        #expect(!onJit)
        // A clean power-off returns to Home, still asking to open Andarium again.
        model.powerOff()
        #expect(model.phase == .home)
        #expect(model.jitStatus.state == .needsReopen)
        #expect(model.jitStatus.state.look.step?.contains("StikDebug") == true)
        // The values set back: the row says JIT is on, and the next start uses it.
        model.guest?.cores = standard.processorCount
        #expect(model.jitStatus.state == .active)
        #expect(model.jitStatus.state.look.title == "JIT is on")
        #expect(model.jitStatus.state.look.step == nil)
        let again = await model.startOnJit(standard)
        #expect(again)
        // Nothing was asked of the debugger on the way: the memory was never lost.
        #expect(driver.jitAsked.count == 1)
    }

    // MARK: A fresh process with no debugger

    /// What a person who does not want the JIT gets: Andarium opened from the
    /// Home Screen shows it off with the step that says how to turn it on, and
    /// starts on the built-in engine without a word about it.
    @Test func aFreshProcessWithNoDebuggerIsOffAndStartsOnTheBuiltInEngineSilently() async {
        let (model, driver) = model(attached: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        let status = model.jitStatus
        #expect(status.state == .off)
        #expect(status.state.look.title == "JIT is off")
        #expect(status.state.look.step == "To use JIT, open Andarium from StikDebug.")
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        // The boot never says it is preparing the JIT, nothing was asked of
        // any debugger, and the start logs no fall-back.
        #expect(!model.preparingJit)
        #expect(driver.jitAsked.isEmpty)
        #expect(model.jitStatus.fallbackLogWhenNotUsed == nil)
        #expect(model.jitStatus.state == .off)
    }

    // MARK: What the guest's settings do to it

    /// The runtime's rule is that the gadget cache's budget stops growing with
    /// memory, so a change of memory alone keeps the prepared memory valid
    /// while a change of vCPU count does not (`jit_matches_prepared`); the
    /// stub holds the same rule.
    @Test func aChangeOfMemoryAloneKeepsItActiveAndAChangeOfCoresDoesNot() async {
        let (model, driver) = model()
        driver.jitHolds = { prepared, guest in
            prepared.processorCount == guest.processorCount && guest.memoryMiB >= 1536
        }
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(model.jitStatus.state == .active)
        model.guest?.memoryMiB = 1536
        #expect(model.jitStatus.state == .active)
        model.guest?.memoryMiB = standard.memoryMiB
        model.guest?.cores = standard.processorCount - 1
        #expect(model.jitStatus.state == .needsReopen)
        model.guest?.cores = standard.processorCount
        #expect(model.jitStatus.state == .active)
    }

    // MARK: Launches that state their engine

    @Test func aLaunchThatKeepsTheGadgetsTellsTheDebuggerToLeaveAndNeverPrepares() async {
        let (model, driver) = model(policy: .forceGadgets)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.map(\.wanted) == [false])
        #expect(!driver.debuggerAttached)
        #expect(model.jitStatus.state == .off)
        // A debugger that attaches later is another attachment, told to leave as
        // the first was; a start and later returns then ask nothing more.
        driver.debuggerAttached = true
        model.applicationActive = false
        model.applicationActive = true
        await model.waitForJit()
        #expect(driver.jitAsked.map(\.wanted) == [false, false])
        #expect(!driver.debuggerAttached)
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        model.applicationActive = false
        model.applicationActive = true
        await model.waitForJit()
        #expect(driver.jitAsked.count == 2)
        #expect(model.jitStatus.state == .off)
    }

    @Test func aLaunchThatKeepsTheGadgetsWithNoDebuggerAsksNothing() async {
        let (model, driver) = model(policy: .forceGadgets, attached: false)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.isEmpty)
    }

    @Test func aLaunchThatRequiresTheJitPreparesLikeAPersonsLaunch() async {
        let (model, driver) = model(policy: .requireJit)
        model.prepareJitIfAttached(standard: standard)
        await model.waitForJit()
        #expect(driver.jitAsked.map(\.wanted) == [true])
        let onJit = await model.startOnJit(standard)
        #expect(onJit)
    }

    @Test func aLaunchThatRequiresTheJitStillRunsOnGadgetsWhenNothingIsAttached() async {
        // The run logs why (`JitAnswer.fallbackLog`); it never fails.
        let (model, driver) = model(policy: .requireJit, attached: false)
        let onJit = await model.startOnJit(standard)
        #expect(!onJit)
        #expect(driver.jitAsked.isEmpty)
    }
}
