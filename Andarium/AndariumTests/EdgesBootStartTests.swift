// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// What a start tells Android of the screen's shape at its boot (`AppModel.edgesToldAtBoot`): decided as the start
/// is accepted, before the guest's view lays out, so that the guest has its area from its first frame, and kept
/// to the cases where the shape is certain: a release that takes it, a normal start, a scene that needs a shape.
/// The text for the kernel argument is made at the launch, for the guest display's own size
/// (`AppModel.edgesBootTelling`).
@MainActor
@Suite(.serialized)
final class EdgesBootStartTests {
    // The model of a test adopts the process's App Intent hub, which the suites of Add to Home Screen replace: these
    // take turns with them (`AndroidAppsHubLock`).
    init() async { await AndroidAppsHubLock.shared.acquire() }
    deinit { Task { await AndroidAppsHubLock.shared.release() } }

    private func model(
        takesAtBoot: Bool = true, displayEdges: Int = 1, area: ScreenArea = .whole, screen: ScreenReading? = ScreenFixtures.island()
    ) -> (AppModel, StubDriver) {
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000)
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(
                version: "17", release: "r31", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages",
                displayEdges: displayEdges, appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        model.screenNativeScale = 1
        model.launchScale = .factor(2)
        model.screenArea = area
        model.screen = screen
        model.fold = screen?.fold
        model.releaseTakesEdgesAtBoot = takesAtBoot
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.refreshPlan()
        return (model, driver)
    }

    /// The scene's first reading, as the first layout brings it.
    private func read(_ model: AppModel, _ reading: ScreenReading = ScreenFixtures.island()) {
        model.fold = reading.fold
        model.screen = reading
    }

    @Test func aStartAtLaunchWaitsForTheFirstReadingAndIsToldThen() async throws {
        let (model, driver) = model(screen: nil)
        #expect(model.edgesNeed == nil && model.edgesBootAwaitsScene(for: .normal))
        let started = Task { @MainActor in await model.startAfterSceneReading(.normal) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(driver.begun.isEmpty, "the start waits for the reading")
        read(model)
        await started.value
        #expect(driver.begun.count == 1)
        #expect(model.edgesLink.outcome == .boot && model.edgesLink.held == model.edgesNeed?.payload)
        #expect(model.guestAreaKind == .whole && model.edgesBootToldAtStart)
    }

    @Test func aStartAtLaunchStartsAsTodayWhenTheReadingDoesNotComeInTime() async throws {
        let (model, driver) = model(screen: nil)
        model.sceneReadingBound = .milliseconds(120)
        let began = ContinuousClock.now
        await model.startAfterSceneReading(.normal)
        #expect(ContinuousClock.now - began >= .milliseconds(120), "the whole bound passed")
        #expect(driver.begun.count == 1)
        #expect(model.edgesLink.outcome == .none && model.edgesLink.held == nil && !model.edgesBootToldAtStart)
        // The reading that comes during the kernel's start changes nothing recorded as told.
        read(model)
        #expect(model.edgesLink.outcome == .none && model.edgesLink.held == nil)
    }

    @Test func nothingWaitsWhereNothingCouldBeToldOrTheReadingIsHere() async throws {
        let long = Duration.seconds(30)
        var cases: [(String, AppModel, StartMode)] = []
        let here = model()
        cases.append(("a reading is here", here.0, .normal))
        let noOption = model(takesAtBoot: false, screen: nil)
        cases.append(("the release does not take the shape", noOption.0, .normal))
        let noHelper = model(displayEdges: 0, screen: nil)
        cases.append(("the release has no helper", noHelper.0, .normal))
        let safe = model(area: .safeArea, screen: nil)
        cases.append(("the safe area is the choice", safe.0, .normal))
        let recovery = model(screen: nil)
        cases.append(("a recovery start", recovery.0, .recovery))
        let homeButton = model(screen: ScreenFixtures.homeButtonPhone())
        cases.append(("a host that is offered no shape", homeButton.0, .normal))
        for (name, model, mode) in cases {
            model.sceneReadingBound = long
            #expect(!model.edgesBootAwaitsScene(for: mode), "\(name)")
            let began = ContinuousClock.now
            await model.awaitSceneReading(for: mode)
            #expect(ContinuousClock.now - began < .seconds(1), "\(name)")
        }
    }

    @Test func aStartTheLaunchHasNoReadingForIsNotWaitedForOnAPersonsStart() throws {
        // A person's start is a tap on Home after the first layout: the reading is here, and `start` is told at once.
        let (model, driver) = model()
        #expect(!model.edgesBootAwaitsScene(for: .normal))
        model.start(.normal)
        #expect(driver.begun.count == 1 && model.edgesLink.outcome == .boot)
    }

    @Test func aReleaseThatTakesTheShapeAtBootStartsToldItAndTheGuestHasItsAreaFromTheFirstFrame() throws {
        let (model, driver) = model()
        let need = try #require(model.edgesNeed)
        #expect(model.guestArea == nil, "before the start the link holds nothing")
        model.start(.normal)
        #expect(driver.begun.count == 1)
        #expect(model.edgesLink.outcome == .boot && model.edgesLink.held == need.payload)
        #expect(model.guestAreaKind == .whole && model.guestArea != nil, "the guest's view lays out at the whole screen")
        #expect(model.edgesBootToldAtStart)
        #expect(!model.edgesNoticeShowing)
    }

    @Test func aStartOfAReleaseThatDoesNotTakeItIsToldNothing() {
        let (model, driver) = model(takesAtBoot: false)
        model.start(.normal)
        #expect(driver.begun.count == 1)
        #expect(model.edgesLink.outcome == .none && model.edgesLink.held == nil)
        #expect(model.guestArea == nil && !model.edgesBootToldAtStart, "the exchange after boot is its only way")
    }

    @Test func aRecoveryStartAReleaseWithNoHelperAndTheSafeAreaAreToldNothing() {
        let recovery = model()
        recovery.0.start(.recovery)
        #expect(recovery.1.begun.map(\.mode) == [.recovery])
        #expect(recovery.0.edgesLink.outcome == .none)
        let noHelper = model(displayEdges: 0)
        noHelper.0.start(.normal)
        #expect(noHelper.1.begun.count == 1 && noHelper.0.edgesLink.outcome == .none)
        let safe = model(area: .safeArea)
        safe.0.start(.normal)
        #expect(safe.1.begun.count == 1 && safe.0.edgesLink.outcome == .none, "the safe area tells no shape")
    }

    @Test func aSceneWhoseReadingsDisagreeIsToldNothing() {
        var reading = ScreenFixtures.island()
        reading.cornersWindow = nil
        let (model, driver) = model(screen: reading)
        #expect(model.edgesNeed == nil, "no shape is needed while the readings disagree")
        model.start(.normal)
        #expect(driver.begun.count == 1)
        #expect(model.edgesLink.outcome == .none && model.guestArea == nil)
    }

    @Test func aStartThatEndedBeforeAndroidWasUpMakesTheNextOneTellNoneOnce() throws {
        let (model, driver) = model()
        model.start(.normal)
        #expect(model.edgesLink.outcome == .boot)
        model.runEnded(RunEnd(result: 0), uptimeSeconds: 5)
        #expect(model.edgesLink.outcome == .none && !model.edgesBootToldAtStart, "nothing of the run stands")
        model.start(.normal)
        #expect(model.edgesLink.outcome == .none && model.edgesLink.held == nil, "the value the guest could not start with is not given again")
        model.runEnded(RunEnd(result: 0), uptimeSeconds: 60)
        model.start(.normal)
        #expect(model.edgesLink.outcome == .boot, "once: the start after it is told again")
        #expect(driver.begun.count == 3)
    }

    @Test func aStartThatEndedAfterAndroidWasUpOrByThePersonDoesNotWithholdTheNextOne() {
        let (model, _) = model()
        model.start(.normal)
        model.finishBoot(.normal)
        model.runEnded(RunEnd(result: 0), uptimeSeconds: 600)
        model.start(.normal)
        #expect(model.edgesLink.outcome == .boot, "the boot completed")
        model.runEnded(RunEnd(result: 0, stoppedByUser: true), uptimeSeconds: 5)
        model.start(.normal)
        #expect(model.edgesLink.outcome == .boot, "the person stopped it")
    }

    @Test func theLaunchTellsTheKernelTheValueOnlyForTheSizeTheGuestWasLaidOutAt() throws {
        let (model, _) = model()
        let need = try #require(model.edgesNeed)
        model.start(.normal)
        let layout = try #require(need.layout)
        let size = try #require(GuestDisplayLayout(scale: model.resolution, points: layout.guest.size, nativeScale: model.screenNativeScale))
        let told = try #require(model.edgesBootTelling(width: size.width, height: size.height))
        #expect(told.payload == need.payload)
        #expect(told.value == EdgesBootValue.value(for: need.payload, width: size.width, height: size.height))
        #expect(told.value.hasPrefix("1/\(size.width)x\(size.height)/"))
        // A display of another size, a link that was not told, or a scene that changed since the start: nothing.
        #expect(model.edgesBootTelling(width: size.width + 2, height: size.height) == nil)
        #expect(model.edgesBootTelling(width: size.width, height: size.height - 2) == nil)
        model.screen = ScreenFixtures.pad()
        #expect(model.edgesBootTelling(width: size.width, height: size.height) == nil, "the scene no longer needs the shape that was told")
        model.screen = ScreenFixtures.island()
        model.edgesRunBegan()
        #expect(model.edgesBootTelling(width: size.width, height: size.height) == nil, "the link holds nothing of this boot")
    }
}
