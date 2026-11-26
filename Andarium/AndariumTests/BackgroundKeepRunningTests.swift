// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// The progress a continued task reports is the time it has used, and the
/// system must never see it complete before the time is up; the card says the
/// time left in the application's words.
struct BackgroundKeepRunningTimelineTests {
    private let start: TimeInterval = 1_000
    private let words = BackgroundJob.Configuration.andarium.words

    private func timeline(minutes: Int) -> BackgroundJobTimeline {
        BackgroundJobTimeline(started: start, limit: TimeInterval(minutes * 60))
    }

    @Test func progressFollowsTheTimeUsedAndNeverCompletesEarly() {
        let job = timeline(minutes: 30)
        #expect(job.totalUnits == 1800)
        #expect(job.completedUnits(at: start) == 0)
        #expect(job.completedUnits(at: start + 600) == 600)
        // Held below the total until the time is up.
        #expect(job.completedUnits(at: start + 1799.5) == 1799)
        #expect(!job.isOver(at: start + 1799.5))
        #expect(job.isOver(at: start + 1800))
        #expect(job.completedUnits(at: start + 1800) == 1800)
        #expect(job.completedUnits(at: start + 9000) == 1800)
    }

    @Test func aClockBeforeTheStartCountsAsNothingUsed() {
        let job = timeline(minutes: 15)
        #expect(job.elapsed(at: start - 30) == 0)
        #expect(job.remaining(at: start - 30) == 900)
    }

    @Test func theCardSaysHowMuchTimeIsLeftInWholeMinutes() {
        let job = timeline(minutes: 30)
        #expect(job.subtitle(at: start, words: words) == "30 minutes left")
        #expect(job.subtitle(at: start + 61, words: words) == "29 minutes left")
        #expect(job.subtitle(at: start + 1750, words: words) == "1 minute left")
        #expect(job.subtitle(at: start + 1800, words: words) == "Finishing")
    }

    @Test func theLimitsAreWrittenAsTheSystemWritesALengthOfTime() {
        #expect(KeepRunningLimit.choicesMinutes.map { BackgroundWords.timeLimit(minutes: $0) }
            == ["15 minutes", "30 minutes", "1 hour", "2 hours"])
    }
}

/// The task is Andarium's own: its identifier is under the application's
/// bundle identifier, which the Info.plist permits.
struct BackgroundKeepRunningIdentifierTests {
    @Test func theTaskIdentifierIsPermittedByTheInfoPlistUnderTheBundleIdentifier() throws {
        let bundle = try #require(Bundle.main.bundleIdentifier)
        let identifier = BackgroundJob.Configuration.andarium.identifier
        #expect(identifier == bundle + ".guest.job")
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        #expect(permitted == [bundle + ".guest.*"], "\(String(describing: permitted))")
        // A wildcard names a prefix: the identifier is under it.
        let prefix = try #require(permitted?.first?.dropLast())
        #expect(identifier.hasPrefix(prefix))
    }
}

/// What the device offers is the rule on what the system says: the window where
/// the system can show one, the continued task everywhere but on a Mac.
@MainActor
struct BackgroundKeepRunningSupportTests {
    @Test func theHostsSupportIsTheRuleOnWhatTheSystemSays() {
        let host = AppEntry.hostDevice()
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        #expect(host.backgroundSupport == BackgroundSupport.of(
            pictureInPictureSupported: GuestPictureInPicture.isSupported, onMac: onMac))
        #expect(host.backgroundSupport.keepRunning == !onMac)
        #expect((host.idiom == .mac) == onMac)
    }
}

/// The free space is read while the guest runs in front, behind the screen for
/// its media, for the window and for the task; a paused guest needs none.
struct BackgroundKeepRunningSpaceWatchTests {
    private func watches(
        _ phase: PauseController.Phase, runActive: Bool = true, normalRun: Bool = true, booted: Bool = true,
        holdsStill: Bool = false
    ) -> Bool {
        LiveRuntime.watchesSpace(
            runActive: runActive, normalRun: normalRun, booted: booted, holdsStill: holdsStill, phase: phase)
    }

    @Test func everyPhaseThatRunsTheGuestIsWatched() {
        for phase in [PauseController.Phase.foreground, .media, .pictureInPicture, .job] {
            #expect(watches(phase), "\(phase)")
        }
        #expect(!watches(.paused))
    }

    @Test func nothingIsWatchedBeforeTheBootOutsideANormalRunOrOverAGuestThatHoldsStill() {
        for phase in [PauseController.Phase.foreground, .media, .pictureInPicture, .job] {
            #expect(!watches(phase, runActive: false), "\(phase)")
            #expect(!watches(phase, normalRun: false), "\(phase)")
            #expect(!watches(phase, booted: false), "\(phase)")
            #expect(!watches(phase, holdsStill: true), "\(phase)")
        }
    }
}

// MARK: Fakes

/// A task scheduler that iOS does not answer until the test says so.
@MainActor
private final class FakeJobScheduler: BackgroundJobScheduling {
    private(set) var registrations: [String] = []
    private(set) var submissions: [(identifier: String, title: String, subtitle: String)] = []
    private(set) var withdrawn: [String] = []
    private var started: (@MainActor (any BackgroundJobTask) -> Void)?

    func register(identifier: String, started: @escaping @MainActor (any BackgroundJobTask) -> Void) -> Bool {
        registrations.append(identifier)
        self.started = started
        return true
    }

    func submit(identifier: String, title: String, subtitle: String, refused: @escaping @MainActor (Error) -> Void) {
        submissions.append((identifier, title, subtitle))
    }

    func cancelRequest(identifier: String) { withdrawn.append(identifier) }

    /// iOS starts the task it was asked for, now or late.
    func start(_ task: FakeJobTask) { started?(task) }
}

/// The continued task iOS gives a job: it records how the job completes it.
@MainActor
private final class FakeJobTask: BackgroundJobTask {
    let progress = Progress()
    let title = "Android keeps running"
    private(set) var completions: [Bool] = []
    private var expiration: (() -> Void)?

    func onExpiration(_ handler: @escaping () -> Void) { expiration = handler }
    func updateTitle(_ title: String, subtitle: String) {}
    func setTaskCompleted(success: Bool) { completions.append(success) }

    /// iOS ends the task before the job does.
    func expire() { expiration?() }
}

@MainActor
private final class Calls {
    var entries: [String] = []
}

/// What the policy does at each edge; the calls are recorded in order.
@MainActor
private final class PolicyEffects: PauseEffects, MediaBackgroundEffects {
    let calls: Calls
    init(_ calls: Calls) { self.calls = calls }

    func holdGuestGPU() { calls.entries.append("hold") }
    func releaseGuestGPU() { calls.entries.append("release") }
    func flushGuest(until deadline: DispatchTime?) { calls.entries.append("flush") }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) { calls.entries.append("quiesce \(reason)") }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        calls.entries.append("resume")
        finished()
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) {
        calls.entries.append("suspend \(reason)")
        finished()
    }
    func guestProcessorTime() async -> UInt64? { 5 }

    var display: Bool? = true
    func armGuestGPUHold(after seconds: TimeInterval) {}
    var guestDisplayActive: Bool? { display }
    func pressPowerKey() {
        calls.entries.append("power")
        display = !(display ?? true)
    }
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool { display == false }
    func setPageCacheTrimming(_ enabled: Bool) {}
    func setBackgroundThrottle(_ enabled: Bool) {}
    func setMicrophoneClosed(_ closed: Bool) {}
    func setAudioBackground(_ mode: AudioBackground) {}
    func stopPictureInPicture() { calls.entries.append("stop window") }
    func dispatchMedia(_ op: AndroidMediaOp, package: String) {}
}

/// How a run of the guest can end. Every one of them returns the runtime's
/// status to the runtime.
struct KeepRunningRunEnd: CustomTestStringConvertible, Sendable {
    let name: String
    let result: Int32
    var testDescription: String { name }

    static let all = [
        KeepRunningRunEnd(name: "the guest powered off", result: 0),
        KeepRunningRunEnd(name: "the runtime refused to start it", result: -4),
        KeepRunningRunEnd(name: "the guest stopped with an error", result: -5),
    ]
}

/// The job keeps a guest running in the background, so it belongs to one run
/// of that guest. When the run returns, whichever way it ended, the job
/// completes its task and leaves the application free to be suspended. A job
/// that outlived the run held a dead application in the background until its
/// time was up.
@MainActor
struct BackgroundKeepRunningTests {
    private let scheduler = FakeJobScheduler()
    private let task = FakeJobTask()
    private let calls = Calls()
    private let background: LiveBackground
    private let controller: PauseController
    private let effects: PolicyEffects
    private let tracker = StateTracker()

    @MainActor
    private final class StateTracker {
        var states: [KeepRunningState] = []
    }

    init() throws {
        background = LiveBackground(scheduler: scheduler)
        effects = PolicyEffects(calls)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-keep-running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = PauseMarker(url: directory.appendingPathComponent("pause.json"))
        let background = background
        controller = PauseController(
            effects: effects, marker: marker, spaceWait: { _ in },
            media: MediaBackground(
                effects: effects, mode: { .keepRunning }, run: { MediaRunConditions() },
                window: { background.windowState }, jobActive: { background.job.isRunning }))
        controller.guestDidStart()
        background.pause = controller
        controller.onMediaChanged = { background.policyChanged() }
        let tracker = tracker
        background.keepRunningChanged = { tracker.states.append($0) }
    }

    /// Starts the job and lets iOS run it, as for a guest that is up.
    private func startRunningJob() {
        background.startKeepRunning(limitMinutes: 15)
        scheduler.start(task)
    }

    @Test func theTaskCardIsTheApplicationsOwnAndSaysTheWholeTimeBeforeItStarts() {
        background.startKeepRunning(limitMinutes: 30)
        #expect(background.job.state == .submitted)
        #expect(scheduler.registrations == [BackgroundJob.Configuration.andarium.identifier])
        #expect(scheduler.submissions.map(\.title) == ["Android keeps running"])
        #expect(scheduler.submissions.map(\.subtitle) == ["30 minutes left"])
        #expect(tracker.states.suffix(1) == [.waiting])
    }

    @Test func theSettingsButtonFollowsTheTaskFromAskedToRunningToOver() {
        background.startKeepRunning(limitMinutes: 15)
        scheduler.start(task)
        #expect(tracker.states.suffix(2) == [.waiting, .running])
        background.stopKeepRunning()
        #expect(tracker.states.last == .idle)
        #expect(!KeepRunningState.idle.isOn)
    }

    @Test(arguments: KeepRunningRunEnd.all)
    func aRunningJobCompletesWhenTheRunEnds(_ end: KeepRunningRunEnd) {
        startRunningJob()
        #expect(background.job.isRunning)

        background.guestEnded(result: end.result)

        #expect(background.job.state == .idle)
        // The guest finishing is the job's work done; an error is not.
        #expect(task.completions == [end.result == 0])
    }

    @Test(arguments: KeepRunningRunEnd.all)
    func aJobThatIOSHasNotStartedIsWithdrawnWhenTheRunEnds(_ end: KeepRunningRunEnd) {
        background.startKeepRunning(limitMinutes: 15)
        #expect(background.job.state == .submitted)

        background.guestEnded(result: end.result)

        #expect(background.job.state == .idle)
        #expect(scheduler.withdrawn == [BackgroundJob.Configuration.andarium.identifier])
        #expect(task.completions.isEmpty)

        // iOS may have started it already: the task is completed at once and
        // does not bring the job back.
        scheduler.start(task)
        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
    }

    @Test(arguments: KeepRunningRunEnd.all)
    func aRunEndedWithNoJobAsksForNothing(_ end: KeepRunningRunEnd) {
        background.guestEnded(result: end.result)
        #expect(background.job.state == .idle)
        #expect(scheduler.registrations.isEmpty)
        #expect(scheduler.withdrawn.isEmpty)
        #expect(task.completions.isEmpty)
    }

    @Test func theTaskIsCompletedOnce() {
        startRunningJob()
        background.guestEnded(result: 0)
        background.job.guestRunEnded(result: 0)
        background.stopKeepRunning()
        #expect(task.completions == [true])
    }

    /// In the background the job is what keeps the process running, so its end
    /// is what lets the policy pause the guest.
    @Test func theEndOfTheTaskLetsThePolicyPauseTheGuest() async throws {
        startRunningJob()
        controller.didEnterBackground()
        #expect(controller.phase == .job)
        calls.entries.removeAll()

        task.expire()
        // iOS expires the task on its own queue; the job hands it to the main one.
        let deadline = ContinuousClock.now + .seconds(5)
        while background.job.state != .idle, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
        #expect(calls.entries.contains("quiesce job ended"))
        #expect(controller.phase == .paused)
    }

    @Test func theUserStoppingTheTaskBehindTheEdgePausesTheGuest() {
        startRunningJob()
        controller.didEnterBackground()
        calls.entries.removeAll()
        background.stopKeepRunning()
        #expect(calls.entries.filter { $0 == "quiesce job ended" }.count == 1)
        #expect(controller.phase == .paused)
    }

    /// The runtime's order at a run's end: the task first, the policy's own
    /// input after it, so that a guest that finished is the task's work done.
    @Test func aRunEndingBehindTheTaskLeavesNothingToQuiesce() {
        startRunningJob()
        controller.didEnterBackground()
        calls.entries.removeAll()
        background.guestEnded(result: 0)
        controller.guestDidEnd()
        #expect(!calls.entries.contains("quiesce job ended"))
        #expect(task.completions == [true])
        #expect(background.job.state == .idle)
    }

    /// A call, a route lost or Siri pauses the guest behind the edge: the task
    /// that stays would show, and count, the time of a guest that does not run.
    @Test func aGuestThePolicyPausedBehindTheEdgeEndsItsTask() {
        startRunningJob()
        controller.didEnterBackground()
        #expect(background.job.isRunning)

        controller.audioEvent(.interruptionBegan)

        #expect(controller.phase == .paused)
        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
    }

    @Test func aGuestPausedForSpaceHasNoTask() {
        startRunningJob()
        #expect(controller.beginSpacePause())
        background.spacePauseChanged(begun: true)
        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
    }

    @Test func theTaskOfAGuestInFrontStaysWhilePolicyChanges() {
        startRunningJob()
        background.policyChanged()
        #expect(controller.phase == .foreground)
        #expect(background.job.isRunning)
        #expect(task.completions.isEmpty)
    }

    @Test func theUserStoppingTheJobCompletesItsTaskAsFailed() {
        startRunningJob()
        background.stopKeepRunning()
        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
    }

    @Test func iOSExpiringTheTaskEndsTheJob() async throws {
        startRunningJob()
        task.expire()
        let deadline = ContinuousClock.now + .seconds(5)
        while background.job.state != .idle, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(background.job.state == .idle)
        #expect(task.completions == [false])
    }

    // MARK: The window

    @Test func theWindowsEdgesReachThePolicy() {
        // No window can show in a test: the guest is paused at the edge, and
        // the window's late edges change nothing.
        controller.didEnterBackground()
        #expect(background.windowState == .none)
        calls.entries.removeAll()
        background.pictureInPictureDidStart()
        background.pictureInPictureDidStop()
        background.pictureInPictureDidFailToStart()
        #expect(calls.entries.isEmpty)
    }
}

// MARK: Choosing another mode while a stay is under way

/// The session's Settings has Home's row, so the choice can change while Android
/// runs: through the model, the task and the policy of the live runtime. A stay
/// that waits or runs belongs to Keep running and ends exactly as Stop ends it
/// (the request is withdrawn, the task is completed as stopped); the next leave
/// reads the new choice.
@MainActor
struct BackgroundKeepRunningChoiceTests {
    private let scheduler = FakeJobScheduler()
    private let task = FakeJobTask()
    private let calls = Calls()
    private let background: LiveBackground
    private let controller: PauseController
    private let model: AppModel
    private let driver = StubDriver(plan: .normal)

    init() throws {
        var host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000)
        host.backgroundSupport = .all
        var guest = Guest.fresh(on: host)
        guest.background = .keepRunning
        let model = AppModel(
            guest: guest, host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages",
                mediaBridge: nil, appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        model.driver = driver
        model.launchApplied = true
        model.mediaPassthroughOffered = true
        model.phase = .running(.normal)
        self.model = model

        let background = LiveBackground(scheduler: scheduler)
        self.background = background
        let effects = PolicyEffects(calls)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-keep-running-choice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = PauseMarker(url: directory.appendingPathComponent("pause.json"))
        let controller = PauseController(
            effects: effects, marker: marker, spaceWait: { _ in },
            media: MediaBackground(
                effects: effects, mode: { model.backgroundModeInForce ?? .pause }, run: { MediaRunConditions() },
                window: { background.windowState }, jobActive: { background.job.isRunning }))
        controller.guestDidStart()
        self.controller = controller
        background.pause = controller
        controller.onMediaChanged = { background.policyChanged() }
        // What the live runtime does with the driver's three calls.
        background.keepRunningChanged = { model.keepRunning = $0 }
        driver.onStartKeepRunning = { background.startKeepRunning(limitMinutes: $0) }
        driver.onStopKeepRunning = { background.stopKeepRunning() }
        driver.onBackgroundModeChanged = { controller.backgroundModeChanged() }
    }

    private static let others: [BackgroundMode] = [.pause, .media, .pictureInPicture]

    private func startRunningStay() {
        model.toggleKeepRunning()
        scheduler.start(task)
    }

    @Test func aStayThatWaitsIsWithdrawnByEveryOtherChoice() throws {
        for mode in Self.others {
            let rig = try Self()
            rig.model.toggleKeepRunning()
            #expect(rig.background.job.state == .submitted, "\(mode)")
            #expect(rig.model.keepRunning == .waiting, "\(mode)")
            rig.model.setBackgroundMode(mode)
            #expect(rig.background.job.state == .idle, "\(mode)")
            #expect(rig.scheduler.withdrawn == [BackgroundJob.Configuration.andarium.identifier], "\(mode)")
            #expect(rig.model.keepRunning == .idle, "\(mode)")
            // iOS answers the withdrawn request late: its task is finished, not adopted.
            rig.scheduler.start(rig.task)
            #expect(rig.task.completions == [false], "\(mode)")
            #expect(rig.background.job.state == .idle, "\(mode)")
            rig.controller.didEnterBackground()
            #expect(rig.controller.phase == .paused, "\(mode)")
        }
    }

    @Test func aStayThatRunsIsEndedByEveryOtherChoiceAsStopEndsIt() throws {
        for mode in Self.others {
            let rig = try Self()
            rig.startRunningStay()
            #expect(rig.model.keepRunning == .running, "\(mode)")
            rig.model.setBackgroundMode(mode)
            #expect(rig.task.completions == [false], "\(mode)")
            #expect(rig.background.job.state == .idle, "\(mode)")
            #expect(rig.model.keepRunning == .idle, "\(mode)")
            #expect(rig.driver.keepRunningAsks == [30, nil], "\(mode)")
            // The next leave reads the new choice: no task keeps the guest.
            rig.controller.didEnterBackground()
            #expect(rig.controller.phase == .paused, "\(mode)")
            #expect(!rig.controller.keepsGuestRunning, "\(mode)")
        }
    }

    @Test func theSameChoiceKeepsTheStayAndTheNextLeaveKeepsTheGuest() throws {
        let rig = try Self()
        rig.startRunningStay()
        rig.model.setBackgroundMode(.keepRunning)
        #expect(rig.model.keepRunning == .running)
        #expect(rig.task.completions.isEmpty)
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .job)
    }

    @Test func aCallThatStandsIsNotEndedByTheChoiceAndAStayStartedAfterItIsKept() throws {
        let rig = try Self()
        rig.startRunningStay()
        rig.controller.audioEvent(.interruptionBegan)
        rig.model.setBackgroundMode(.pictureInPicture)
        #expect(rig.task.completions == [false])
        // The call goes on across the leave: nothing is kept for the window.
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .paused)
        rig.controller.willEnterForeground()
        // The call ended in front, and the person chooses Keep running again
        // and starts a new stay: the next leave keeps the guest for it.
        rig.controller.audioEvent(.interruptionEnded(shouldResume: false))
        rig.model.setBackgroundMode(.keepRunning)
        #expect(rig.driver.backgroundModeChanges == 2)
        rig.model.toggleKeepRunning()
        #expect(rig.model.keepRunning == .waiting)
    }
}
