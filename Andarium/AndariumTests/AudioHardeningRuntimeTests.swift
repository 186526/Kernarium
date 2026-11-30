// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
import UIKit
@testable import Andarium

/// What the real runtime does about Android's audio hardening (`AudioHardeningOff`, whose attempts the package's
/// tests hold): a normal run sends the command once at each boot that completes, in every background setting, and
/// again after the guest restarts inside the run; a run that has ended sends nothing. The guest's shell is a
/// stand-in that records what the runtime asked.
@MainActor
@Suite(.serialized)
final class AudioHardeningRuntimeTests {
    // The model of a test adopts the process's App Intent hub, which the suites of Add to Home Screen replace: these
    // take turns with them (`AndroidAppsHubLock`).
    init() async { await AndroidAppsHubLock.shared.acquire() }
    deinit { Task { await AndroidAppsHubLock.shared.release() } }

    private static let applied = GuestShellOutput(
        text: "calling AudioManager.setHardeningOverride(HARDENING_DISABLE)\n", exitCode: 0)
    private static let refused = GuestShellOutput(
        text: "calling AudioManager.setHardeningOverride(HARDENING_DISABLE)\nException occurred while executing 'set-hardening':\n",
        exitCode: 255)

    /// The guest's shell: the hardening command is answered from `answers` (the last repeats) and counted; anything
    /// else the runtime asks (the screen's shape, the rotation) is answered with an empty success.
    @MainActor private final class Shell {
        private(set) var hardening = 0
        private(set) var others = 0
        private var answers: [GuestShellOutput]

        init(_ answers: [GuestShellOutput]) { self.answers = answers }

        func run(_ command: String, _ limit: Duration) async throws -> ShellResult {
            guard command == AudioHardening.disableCommand else {
                others += 1
                return ShellResult(exitCode: 0)
            }
            hardening += 1
            let answer = answers.count > 1 ? answers.removeFirst() : answers[0]
            return ShellResult(stdout: Data(answer.text.utf8), exitCode: answer.exitCode)
        }
    }

    private struct Rig {
        let model: AppModel
        let runtime: LiveRuntime
        let directory: URL
        let shell: Shell
    }

    /// An application model on a real runtime over empty storage, whose guest has `background` and whose shell
    /// answers the hardening command with `answers`.
    private func rig(background: BackgroundMode = .default, answers: [GuestShellOutput] = [applied]) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let systemDirectory = try #require(Bundle.main.resourceURL).appendingPathComponent(SystemFolder.name)
        let release = try SystemFolder.release(in: systemDirectory)
        let storage = TwoDiskStorage(
            locations: GuestLocations(directory: directory), release: release.identity, releaseDirectory: systemDirectory)
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 41_000_000_000)
        var guest = Guest.fresh(on: host)
        guest.background = background
        let model = AppModel(
            guest: guest, host: host,
            system: SystemInfo(version: "17", release: "r31", kernel: "Linux", architecture: "arm64", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        model.launchApplied = true
        let runtime = LiveRuntime(
            model: model, storage: storage, marker: PauseMarker(url: directory.appendingPathComponent("pause.json")))
        model.driver = runtime
        model.snapshotDriver = runtime
        runtime.prepareFilesOverride = { _ in }
        let shell = Shell(answers)
        runtime.runtimeShellOverride = { command, limit in try await shell.run(command, limit) }
        return Rig(model: model, runtime: runtime, directory: directory, shell: shell)
    }

    private func layOut(_ runtime: LiveRuntime) {
        let view = GuestMetalView(frame: .zero, device: nil)
        runtime.viewDidLayout(view, GuestDisplayGeometry(pixelSize: CGSize(width: 100, height: 100), dotsPerInch: 160))
    }

    /// The runtime's run: it begins when the test starts the guest and ends, with result 0, when the test lets it.
    private nonisolated final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var began = false
        private let gate = DispatchSemaphore(value: 0)
        func body() -> Int32 {
            lock.withLock { began = true }
            gate.wait()
            return 0
        }
        var hasBegun: Bool { lock.withLock { began } }
        func end() { gate.signal() }
    }

    private func until(_ seconds: Double = 8, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    /// A moment in which nothing is expected to happen.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    /// Starts the rig's guest as `mode` and returns once the run has begun.
    private func begin(_ rig: Rig, _ run: Run, mode: StartMode = .normal) async throws {
        rig.runtime.guestRunOverride = { run.body() }
        rig.model.start(mode)
        layOut(rig.runtime)
        try #require(await until { run.hasBegun }, "the run never began")
    }

    private func finish(_ rig: Rig, _ run: Run, clean: Bool = true) async {
        run.end()
        _ = await until { rig.model.phase == .home || rig.model.phase == .failed }
        if clean { try? FileManager.default.removeItem(at: rig.directory) }
    }

    @Test func aNormalRunAsksOnceAtEachBootThatCompletesAndAgainAfterEachRestartOfTheGuest() async throws {
        let rig = try rig()
        let run = Run()
        try await begin(rig, run)
        #expect(rig.shell.hardening == 0, "nothing is asked before Android says its boot is done")
        #expect(rig.runtime.audioHardening?.phase == .waiting)

        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        try #require(await until { rig.shell.hardening == 1 && rig.runtime.audioHardening?.phase == .off })
        // The same boot reported again, and a console that says nothing new, ask nothing more.
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        rig.runtime.reached([], bootCompleted: false, recoveryStarted: false)
        await settle()
        #expect(rig.shell.hardening == 1)

        // The guest restarts itself in place: Android's memory is new, and so is the question.
        rig.runtime.guestRestarted(.began(restart: 1))
        #expect(rig.runtime.audioHardening?.phase == .waiting)
        rig.runtime.guestRestarted(.booted(restart: 1))
        await settle()
        #expect(rig.shell.hardening == 1, "the restarted guest is asked when it completes its boot, not before")
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        try #require(await until { rig.shell.hardening == 2 && rig.runtime.audioHardening?.phase == .off })
        #expect(rig.runtime.audioHardening?.boots == 2)
        await finish(rig, run)
    }

    @Test func everyBackgroundSettingAsksAtTheBootThatCompletes() async throws {
        for mode in BackgroundMode.allCases {
            let rig = try rig(background: mode)
            let run = Run()
            try await begin(rig, run)
            rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
            #expect(await until { rig.shell.hardening == 1 && rig.runtime.audioHardening?.phase == .off }, "\(mode)")
            await finish(rig, run)
        }
    }

    @Test func aGuestThatRefusedTheCommandIsAskedAgainWithinTheBoot() async throws {
        let rig = try rig(answers: [Self.refused, Self.applied])
        let run = Run()
        try await begin(rig, run)
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        try #require(await until { rig.shell.hardening >= 1 })
        #expect(rig.runtime.audioHardening?.phase == .running)
        // The first retry is two seconds after the refusal.
        try #require(await until(8) { rig.shell.hardening == 2 && rig.runtime.audioHardening?.phase == .off })
        await finish(rig, run)
    }

    @Test func aRecoveryStartAsksNothingAndMakesNoAttempts() async throws {
        let rig = try rig()
        let run = Run()
        try await begin(rig, run, mode: .recovery)
        #expect(rig.runtime.audioHardening == nil)
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        await settle()
        #expect(rig.shell.hardening == 0)
        await finish(rig, run)
    }

    @Test func aRunThatEndsStopsTheAttemptsAndTheNextRunStartsClean() async throws {
        let rig = try rig(answers: [Self.refused])
        let run = Run()
        try await begin(rig, run)
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        try #require(await until { rig.shell.hardening >= 1 })
        let machine = try #require(rig.runtime.audioHardening)
        await finish(rig, run, clean: false)
        #expect(rig.runtime.audioHardening == nil && machine.phase == .stopped)
        await settle()
        let asked = rig.shell.hardening
        await settle()
        #expect(rig.shell.hardening == asked, "no attempt after the run's end")

        // Another run of the same runtime has a machine of its own, which asks at its own boot.
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let second = Run()
        rig.runtime.guestRunOverride = { second.body() }
        rig.model.start(.normal)
        layOut(rig.runtime)
        try #require(await until { second.hasBegun }, "the second run never began")
        let fresh = try #require(rig.runtime.audioHardening)
        #expect(fresh !== machine && fresh.phase == .waiting)
        rig.runtime.reached([], bootCompleted: true, recoveryStarted: false)
        try #require(await until { rig.shell.hardening > asked })
        await finish(rig, second)
    }
}
