// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// A timer counts from the moment it is asked for, not from the moment the
/// main actor gets to it: the edge's write-back waits on the main actor, and a
/// window's three seconds are the three seconds from the leave.
@MainActor
struct SystemPauseTimersTests {
    @Test func aWaitOnTheMainActorAfterSchedulingDoesNotMoveTheDeadline() async throws {
        let timers = SystemPauseTimers()
        let asked = ContinuousClock.now
        var firedAt: ContinuousClock.Instant?
        let handle = timers.schedule(after: 0.6) { firedAt = ContinuousClock.now }
        // A synchronous wait on the main actor, as the edge's write-back is.
        usleep(600_000)
        let deadline = ContinuousClock.now + .seconds(5)
        while firedAt == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        handle.cancel()
        let fired = try #require(firedAt, "the timer never fired")
        let elapsed = (fired - asked) / .seconds(1)
        #expect(elapsed >= 0.59, "fired early: \(elapsed) s")
        #expect(elapsed < 0.95, "the wait moved the deadline: \(elapsed) s")
    }

    @Test func aCancelledTimerNeverFires() async throws {
        let timers = SystemPauseTimers()
        var fired = false
        let handle = timers.schedule(after: 0.1) { fired = true }
        handle.cancel()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!fired)
    }
}
