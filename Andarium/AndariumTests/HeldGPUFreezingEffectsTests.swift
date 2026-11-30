// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// What the application's media effects do with the freezer of the guest
/// processes that wait on the held GPU: the watch begins it, the release thaws
/// what was frozen before it returns (and waits only a bounded time for it),
/// and the run's end forgets it.
private nonisolated final class Commands: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var values: [String] { lock.withLock { items } }
}

private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func pass() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

/// The fakes run off the main actor, as the runtime's shell and readings do:
/// the release waits for the thaw with the main thread blocked.
///
/// A guest whose activity manager lists Chrome's GPU service, with no player
/// started; a thaw can be held until the test lets it go.
private nonisolated final class Guest: GuestShell, @unchecked Sendable {
    let commands = Commands()
    private let lock = NSLock()
    private var held: Gate?

    func holdThaw() -> Gate {
        let gate = Gate()
        lock.withLock { held = gate }
        return gate
    }

    func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
        commands.add(command)
        if command.hasPrefix("am unfreeze "), let gate = lock.withLock({ held }) { await gate.pass() }
        switch command {
        case AndroidProcessList.command:
            return GuestShellOutput(
                text: "  #12: prcl TRNB -------TI 4160:com.android.chrome:privileged_process0/u0a126 act:client",
                exitCode: 0)
        case AudioPlaybackList.command:
            return GuestShellOutput(text: "", exitCode: 1)
        case "am freeze --sticky 4160":
            return GuestShellOutput(text: "Freezing process x (4160) sticky=true\n", exitCode: 0)
        case "am unfreeze 4160":
            return GuestShellOutput(text: "Unfreezing process x (4160) sticky=false\n", exitCode: 0)
        default:
            return GuestShellOutput(text: "", exitCode: 127)
        }
    }
}

private nonisolated final class Waiting: @unchecked Sendable {
    private let lock = NSLock()
    private var reading = GPUWaiterReading(held: true, waiters: [])
    var value: GPUWaiterReading {
        get { lock.withLock { reading } }
        set { lock.withLock { reading = newValue } }
    }
}

@MainActor
struct HeldGPUFreezingEffectsTests {
    private func effects(guest: Guest, waiting: Waiting) -> LiveMediaEffects {
        let effects = LiveMediaEffects(
            queue: DispatchQueue(label: "held-gpu-freezing-test"), bound: GuestGPUHoldBound { }, microphone: { _ in })
        effects.makeFreezing = {
            HeldGPUFreezeSession(
                shell: guest, readWaiters: { waiting.value }, guestCanBeAsked: { true },
                wait: { _ in try? await Task.sleep(for: .milliseconds(20)) })
        }
        return effects
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private let chrome = GPUWaiter(pid: 4160, command: "ileged_process0")

    /// Red: a release that finds nothing frozen still asks the guest, or waits.
    @Test func aReleaseWithNothingFrozenAsksNothingOfTheGuest() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        effects.watchHeldGPUWaiters()
        try? await Task.sleep(for: .milliseconds(150))
        let began = ContinuousClock.now
        effects.unfreezeHeldGPUWaiters()
        #expect(ContinuousClock.now - began < .milliseconds(500), "a release with nothing frozen waited")
        #expect(guest.commands.values.isEmpty, "the guest was asked with nobody waiting: \(guest.commands.values)")
        effects.forgetHeldGPUWaiters()
    }

    /// Red: the thaw is not finished when the release returns (the wake key
    /// follows it), or goes on freezing after the hold ended.
    @Test func theReleaseThawsWhatWasFrozenBeforeItReturns() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        #expect(await eventually { guest.commands.values.contains("am freeze --sticky 4160") })
        effects.unfreezeHeldGPUWaiters()
        #expect(guest.commands.values.last == "am unfreeze 4160", "the thaw was not done when the release returned: \(guest.commands.values)")
        let count = guest.commands.values.count
        try? await Task.sleep(for: .milliseconds(200))
        #expect(guest.commands.values.count == count, "something was asked of the guest after the release")
        // The next release has nothing left to thaw.
        effects.unfreezeHeldGPUWaiters()
        #expect(guest.commands.values.count == count)
        effects.forgetHeldGPUWaiters()
    }

    /// Red: a guest that does not answer the thaw holds the return for longer
    /// than the policy's bound, or drops the thaw.
    @Test func aThawThatDoesNotAnswerHoldsTheReturnForItsBoundOnly() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        let gate = guest.holdThaw()
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        #expect(await eventually { guest.commands.values.contains("am freeze --sticky 4160") })
        let began = ContinuousClock.now
        effects.unfreezeHeldGPUWaiters()
        let waited = ContinuousClock.now - began
        #expect(waited >= HeldGPUFreezePolicy.thawWait - .milliseconds(100), "the return did not wait for the thaw: \(waited)")
        #expect(waited < HeldGPUFreezePolicy.thawWait + .seconds(1), "the return waited past the bound: \(waited)")
        // The thaw goes on by itself, and finishes once the guest answers.
        await gate.open()
        #expect(await eventually { guest.commands.values.filter { $0 == "am unfreeze 4160" }.count == 1 })
        effects.forgetHeldGPUWaiters()
    }

    /// Red: the run's end keeps what was frozen, or thaws in a guest that is
    /// gone.
    @Test func theEndOfTheRunForgetsWhatWasFrozen() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        #expect(await eventually { guest.commands.values.contains("am freeze --sticky 4160") })
        effects.forgetHeldGPUWaiters()
        let count = guest.commands.values.count
        effects.unfreezeHeldGPUWaiters()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(guest.commands.values.count == count, "a thaw followed the end of the run")
    }
}
