// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import GuestHostCore
import Testing
@testable import Andarium

/// Work that waits on the runtime's serial queue is for the run that asked: it
/// starts only if that run still stands.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var values: [String] { lock.withLock { items } }
}

@MainActor
struct GuestRunOwnerTests {
    private func drain(_ queue: DispatchQueue) {
        queue.sync {}
    }

    @Test func aWriteBackQueuedForARunThatEndedIsNotMadeOnTheNextGuest() throws {
        let calls = Recorder()
        let owner = GuestRunOwner()
        let effects = LivePauseEffects(owner: owner, settleCall: { quiesce in
            calls.add(quiesce ? "quiesce" : "sync")
            return GuestSettle(unflushed: 0, storage: .confirmed, suspension: .notAsked)
        })
        // The worker is busy; the minute's write-back waits behind it, and the
        // run ends and another begins before it starts.
        let gate = DispatchSemaphore(value: 0)
        effects.queue.async { gate.wait() }
        effects.syncGuest(reason: "media")
        owner.advance()
        gate.signal()
        drain(effects.queue)
        #expect(calls.values.isEmpty)
        // The next run's own write-back is made.
        effects.syncGuest(reason: "media")
        drain(effects.queue)
        #expect(calls.values == ["sync"])
    }

    @Test func aTrimQueuedForARunThatEndedIsNotMadeOnTheNextGuest() throws {
        let calls = Recorder()
        let owner = GuestRunOwner()
        let queue = DispatchQueue(label: "test.guest-sync")
        let effects = LiveMediaEffects(
            queue: queue, bound: GuestGPUHoldBound(), owner: owner,
            trimming: { enabled in
                calls.add("trim(\(enabled))")
                return 0
            },
            microphone: { _ in })
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        effects.setPageCacheTrimming(true)
        owner.advance()
        gate.signal()
        drain(queue)
        #expect(calls.values.isEmpty)
        effects.setPageCacheTrimming(true)
        drain(queue)
        #expect(calls.values == ["trim(true)"])
    }

    @Test func aWriteBackForTheRunThatStandsIsMade() throws {
        let calls = Recorder()
        let effects = LivePauseEffects(settleCall: { quiesce in
            calls.add(quiesce ? "quiesce" : "sync")
            return GuestSettle(unflushed: 0, storage: .confirmed, suspension: .notAsked)
        })
        effects.syncGuest(reason: "memory warning")
        drain(effects.queue)
        #expect(calls.values == ["sync"])
    }
}
