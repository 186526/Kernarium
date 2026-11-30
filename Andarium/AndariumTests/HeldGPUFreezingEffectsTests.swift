// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// What the application's media effects do with the freezer of the guest
/// processes that wait on the held GPU: the watch begins it, the release ends
/// the hold and returns at once, the thaw runs off the main actor and says when
/// it is over, and the run's end forgets it. Every wait of these rows is for a
/// signal of the fake guest or of the effects: none is for a time.
private nonisolated final class Commands: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var values: [String] { lock.withLock { items } }
}

/// Holds a caller until a test opens it, and tells a test that one has come.
private actor Gate {
    private var isOpen = false
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watching: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        arrivals += 1
        for continuation in watching { continuation.resume() }
        watching = []
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Returns once a caller has come to the gate.
    func callerHasCome() async {
        if arrivals > 0 { return }
        await withCheckedContinuation { watching.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}

/// The fakes run off the main actor, as the runtime's shell and readings do.
///
/// A guest whose activity manager lists Chrome's GPU service, with no player
/// started; a command can be held until the test lets it go.
private nonisolated final class Guest: GuestShell, @unchecked Sendable {
    let commands = Commands()
    private let lock = NSLock()
    private var gates: [String: Gate] = [:]
    private var unconfirmedThaw = false

    /// The command waits at the returned gate.
    func hold(_ command: String) -> Gate {
        let gate = Gate()
        lock.withLock { gates[command] = gate }
        return gate
    }

    /// Android answers the thaw with nothing it names.
    func refuseTheThaw() { lock.withLock { unconfirmedThaw = true } }

    func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
        commands.add(command)
        if let gate = lock.withLock({ gates[command] }) { await gate.pass() }
        switch command {
        case AndroidProcessList.command:
            return GuestShellOutput(
                text: """
                    #30: home     HOME --------I 1559:org.lineageos.setupwizard/1000 act:activities|recents
                    #12: prcl TRNB -------TI 4160:com.android.chrome:privileged_process0/u0a126 act:client
                    """,
                exitCode: 0)
        case AudioPlaybackList.command:
            return GuestShellOutput(text: "## PlaybackActivityMonitor\n  players:\n", exitCode: 0)
        case "cat /proc/4160/comm":
            return GuestShellOutput(text: "ileged_process0\n", exitCode: 0)
        case "am freeze --sticky 4160":
            return GuestShellOutput(text: "Freezing process x (4160) sticky=true\n", exitCode: 0)
        case "am unfreeze 4160":
            if lock.withLock({ unconfirmedThaw }) { return GuestShellOutput(text: "", exitCode: 255) }
            return GuestShellOutput(text: "Unfreezing process x (4160) sticky=false\n", exitCode: 0)
        default:
            return GuestShellOutput(text: "", exitCode: 127)
        }
    }
}

/// What the runtime says of the waiters, and a signal for each reading.
private nonisolated final class Waiting: @unchecked Sendable {
    private let lock = NSLock()
    private var reading = GPUWaiterReading(held: true, waiters: [])
    private var reads = 0
    private var watching: [CheckedContinuation<Void, Never>] = []

    var value: GPUWaiterReading {
        get { lock.withLock { reading } }
        set { lock.withLock { reading = newValue } }
    }

    func read() -> GPUWaiterReading {
        let (value, ready) = lock.withLock { () -> (GPUWaiterReading, [CheckedContinuation<Void, Never>]) in
            reads += 1
            let ready = watching
            watching = []
            return (reading, ready)
        }
        for continuation in ready { continuation.resume() }
        return value
    }

    /// Returns once the runtime has been read.
    func hasBeenRead() async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Bool in
                if reads > 0 { return true }
                watching.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }
}

/// The end of a thaw, as the effects report it on the main actor.
@MainActor
private final class Ending {
    private(set) var stillFrozen: Int?
    private var waiting: CheckedContinuation<Int, Never>?

    func done(_ count: Int) {
        stillFrozen = count
        waiting?.resume(returning: count)
        waiting = nil
    }

    /// The number of processes that were still frozen when the thaw ended.
    func wait() async -> Int {
        if let stillFrozen { return stillFrozen }
        return await withCheckedContinuation { waiting = $0 }
    }
}

@MainActor
struct HeldGPUFreezingEffectsTests {
    private func effects(guest: Guest, waiting: Waiting) -> LiveMediaEffects {
        let effects = LiveMediaEffects(
            queue: DispatchQueue(label: "held-gpu-freezing-test"), bound: GuestGPUHoldBound { }, microphone: { _ in })
        effects.makeFreezing = {
            HeldGPUFreezeSession(
                shell: guest, readWaiters: { waiting.read() }, guestCanBeAsked: { true },
                wait: { _ in try? await Task.sleep(for: .milliseconds(20)) })
        }
        return effects
    }

    private let chrome = GPUWaiter(pid: 4160, command: "ileged_process0")

    /// Starts a thaw and returns what ends it.
    private func thaw(_ effects: LiveMediaEffects) -> Ending {
        let ending = Ending()
        effects.thawHeldGPUWaiters { ending.done($0) }
        return ending
    }

    /// Red: a release that finds nothing frozen asks the guest, or says a thaw
    /// is due.
    @Test func aReleaseWithNothingFrozenAsksNothingOfTheGuest() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        effects.watchHeldGPUWaiters()
        await waiting.hasBeenRead()
        #expect(!effects.releaseHeldGPUWaiters(), "a release with nothing frozen said a thaw was due")
        let ending = thaw(effects)
        #expect(await ending.wait() == 0)
        #expect(guest.commands.values.isEmpty, "the guest was asked with nobody waiting: \(guest.commands.values)")
        effects.forgetHeldGPUWaiters()
    }

    /// Red: the release waits for the thaw (the main actor is held while it
    /// runs), or the thaw ends before Android was asked.
    @Test func theReleaseReturnsAtOnceAndTheThawEndsWhenAndroidAnswered() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        let thawGate = guest.hold("am unfreeze 4160")
        let freezeGate = guest.hold("am freeze --sticky 4160")
        await freezeGate.open()
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        await freezeGate.callerHasCome()
        #expect(effects.releaseHeldGPUWaiters(), "a release with a process frozen said nothing was due")
        let ending = thaw(effects)
        // The thaw waits at Android; the main actor did not wait for it.
        await thawGate.callerHasCome()
        #expect(ending.stillFrozen == nil, "the thaw was over before Android answered")
        await thawGate.open()
        #expect(await ending.wait() == 0)
        #expect(guest.commands.values.last == "am unfreeze 4160", "\(guest.commands.values)")
        // The next release has nothing left to thaw.
        #expect(!effects.releaseHeldGPUWaiters())
        effects.forgetHeldGPUWaiters()
    }

    /// Red: a freeze that is still being issued when the release comes is left
    /// frozen, or its thaw goes before it.
    @Test func aFreezeInFlightAtTheReleaseIsThawedAfterItAndBeforeTheThawEnds() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        let freezeGate = guest.hold("am freeze --sticky 4160")
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        await freezeGate.callerHasCome()
        // The release comes while Android has not answered the freeze.
        #expect(effects.releaseHeldGPUWaiters(), "the freeze in flight was not marked before the release looked")
        let ending = thaw(effects)
        #expect(ending.stillFrozen == nil)
        await freezeGate.open()
        #expect(await ending.wait() == 0)
        let commands = guest.commands.values
        let frozen = commands.firstIndex(of: "am freeze --sticky 4160")
        let thawed = commands.lastIndex(of: "am unfreeze 4160")
        #expect(frozen != nil && thawed != nil && frozen! < thawed!, "the thaw did not follow the freeze: \(commands)")
        effects.forgetHeldGPUWaiters()
    }

    /// Red: a thaw that Android does not confirm ends as confirmed, or is not
    /// reported, so nothing tries it again.
    @Test func aThawAndroidDoesNotConfirmIsReportedAsStillFrozen() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        let freezeGate = guest.hold("am freeze --sticky 4160")
        await freezeGate.open()
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        await freezeGate.callerHasCome()
        guest.refuseTheThaw()
        #expect(effects.releaseHeldGPUWaiters())
        #expect(await thaw(effects).wait() == 1, "a thaw that Android did not confirm was reported as done")
        // A later try is the next thaw's: the process still counts as frozen.
        #expect(effects.releaseHeldGPUWaiters(), "a process still frozen said nothing was due")
        effects.forgetHeldGPUWaiters()
    }

    /// Red: the run's end keeps what was frozen, or asks a guest that is gone.
    @Test func theEndOfTheRunForgetsWhatWasFrozen() async {
        let guest = Guest()
        let waiting = Waiting()
        let effects = effects(guest: guest, waiting: waiting)
        let freezeGate = guest.hold("am freeze --sticky 4160")
        await freezeGate.open()
        effects.watchHeldGPUWaiters()
        waiting.value = GPUWaiterReading(held: true, waiters: [chrome])
        await freezeGate.callerHasCome()
        effects.forgetHeldGPUWaiters()
        let count = guest.commands.values.count
        #expect(!effects.releaseHeldGPUWaiters(), "a release after the run's end said a thaw was due")
        #expect(await thaw(effects).wait() == 0)
        #expect(guest.commands.values.count == count, "a thaw followed the end of the run")
    }
}
