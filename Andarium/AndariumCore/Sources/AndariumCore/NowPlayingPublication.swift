// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Which plans reach iOS's Now Playing display. iOS extrapolates the position
/// from the elapsed time and the rate it was given, so a plan is published
/// when something other than the passing of time changed: a field, the
/// commands, the rate, or a position that is not where the last one's
/// extrapolation puts it (a seek, a skip, a track that began again).
public struct NowPlayingPublication: Equatable, Sendable {
    /// How far a position may be from the last one's extrapolation before it
    /// is a change, in seconds.
    public static let positionTolerance = 1.5

    private var last: NowPlayingPlan?
    private var lastAt = 0.0

    public init() {}

    /// Whether `plan` (nil: no card) must be given to iOS at `now`. It
    /// remembers the plan it said yes to.
    public mutating func shouldPublish(_ plan: NowPlayingPlan?, now: Double) -> Bool {
        guard Self.differs(plan, from: last, lastAt: lastAt, now: now) else { return false }
        last = plan
        lastAt = now
        return true
    }

    /// Whether `shouldPublish` would say yes, without remembering the plan.
    public func wouldPublish(_ plan: NowPlayingPlan?, now: Double) -> Bool {
        Self.differs(plan, from: last, lastAt: lastAt, now: now)
    }

    /// Forgets what was published: the next plan is published.
    public mutating func reset() {
        last = nil
        lastAt = 0
    }

    static func differs(_ plan: NowPlayingPlan?, from last: NowPlayingPlan?, lastAt: Double, now: Double) -> Bool {
        guard let plan, let last else { return (plan == nil) != (last == nil) }
        var rest = plan
        rest.elapsedSeconds = last.elapsedSeconds
        if rest != last { return true }
        switch (plan.elapsedSeconds, last.elapsedSeconds) {
        case (nil, nil): return false
        case (let new?, let old?):
            let expected = old + last.rate * max(now - lastAt, 0)
            return abs(new - expected) > Self.positionTolerance
        default: return true
        }
    }
}
