// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Testing
@testable import Andarium

/// The bound on the GPU hold at the background edge: the deadline holds through
/// the camera's wait, and the foreground release is the last word.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var values: [String] { lock.withLock { items } }
}

@MainActor
struct GuestGPUHoldBoundTests {
    @Test func aTimerThatWasWithdrawnTakesNothing() throws {
        let recorder = Recorder()
        let bound = GuestGPUHoldBound { recorder.add("hold") }
        bound.arm(after: 0.05)
        bound.withdraw()
        Thread.sleep(forTimeInterval: 0.3)
        #expect(recorder.values.isEmpty)
    }

    @Test func aTimerThatIsNotWithdrawnTakesTheHold() throws {
        let recorder = Recorder()
        let bound = GuestGPUHoldBound { recorder.add("hold") }
        bound.arm(after: 0.05)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(recorder.values == ["hold"])
    }

    @Test func theForegroundReleaseComesAfterAHoldOfTheBoundThatIsUnderWay() throws {
        let order = Recorder()
        let started = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let bound = GuestGPUHoldBound {
            order.add("hold-begin")
            started.signal()
            proceed.wait()
            order.add("hold-end")
        }
        let effects = LivePauseEffects(bound: bound, gpuHold: { value in
            order.add(value == 0 ? "release" : "hold(\(value))")
            return 0
        })
        bound.arm(after: 0)
        #expect(started.wait(timeout: .now() + 5) == .success)
        // The timer has passed its check and lost the processor: the release
        // that comes now waits for the hold, and is the last word.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { proceed.signal() }
        effects.releaseGuestGPU()
        #expect(order.values == ["hold-begin", "hold-end", "release"])
    }

    @Test func theOrdinaryHoldKeepsTheBoundArmedThroughTheCamerasWait() throws {
        let order = Recorder()
        let bound = GuestGPUHoldBound { order.add("bound-hold") }
        let effects = LivePauseEffects(bound: bound, gpuHold: { value in
            // A camera's video that takes its time to end.
            if value == 1 { Thread.sleep(forTimeInterval: 0.5) }
            order.add("hold(\(value))")
            return 1
        })
        bound.arm(after: 0.1)
        effects.holdGuestGPU()
        // The deadline passed in the middle of the wait, and the bound took
        // the gate then.
        #expect(order.values == ["bound-hold", "hold(1)"])
        // Nothing of the bound is left to run later.
        Thread.sleep(forTimeInterval: 0.3)
        #expect(order.values == ["bound-hold", "hold(1)"])
    }

    @Test func aHoldThatReturnsBeforeTheDeadlineWithdrawsTheBound() throws {
        let order = Recorder()
        let bound = GuestGPUHoldBound { order.add("bound-hold") }
        let effects = LivePauseEffects(bound: bound, gpuHold: { value in
            order.add("hold(\(value))")
            return 1
        })
        bound.arm(after: 0.2)
        effects.holdGuestGPU()
        Thread.sleep(forTimeInterval: 0.5)
        #expect(order.values == ["hold(1)"])
    }
}
