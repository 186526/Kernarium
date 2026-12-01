// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the host tells the output about the media its cushion holds
/// (`audio_cushion_command` of the runtime; the raw values are its
/// `KERNARIUM_RUNTIME_AUDIO_CUSHION_*`).
public enum CushionCommand: Int, Equatable, Sendable {
    /// The media was paused: the output stops playing and keeps what it holds.
    case hold = 1
    /// The media plays again: the output plays on from where it stopped.
    case resume = 2
    /// A seek, a skip or a track change: the output drops the sound it holds
    /// ahead of the guest.
    case flush = 3
}

/// When the host tells the output's media cushion to hold, resume or flush,
/// from what the host asks of the guest's media (the operation the machine
/// sent, whoever wanted it: a Lock Screen command, a wake, an interruption)
/// and what the guest's own session says. Like the rest of the
/// policy it is a pure value: nothing here calls the runtime, a timer or the
/// clock.
///
/// The cushion holds seconds of sound the guest was told is played, so a
/// pause that waited for the guest to stop writing would be heard seconds
/// late, and a seek or a track change would play the old sound first. The
/// rules, which `BackgroundMediaMachine` asks at every input while the output
/// keeps a cushion:
///
/// - A Pause that goes out holds at once, and a Play that goes out resumes at
///   once. The guest's session answers the Pause with a paused state; a session
///   that still says playing after `pauseAnswerBound` is a Pause the guest did
///   not obey, and the hold ends (`recheck`), so a refused Pause never leaves
///   the output silent.
/// - A session that goes from playing to paused holds too, whoever paused it
///   (the guest's own controls, a call, an interruption the policy answered),
///   also within the last seconds of a track, and one that plays again
///   resumes.
/// - A skip, a seek and a fast forward that go out flush at once; a session
///   that reports a seek (its position is not where the last reading put it,
///   the readings of the media bridge being anchored at the host's clock), a
///   track change in the middle of a track or another session flushes again,
///   because the guest wrote more of the old sound while the command was on its
///   way. A track that ended and went on to the next flushes nothing: its last
///   seconds are heard, and so does a track that repeats (a jump back to its
///   start from inside its tail). A new length of the same track is a
///   correction, no seek.
/// - Around a hold the guest reports the held sound as presented, and a flush
///   drops sound it counted as played, so a position is no seek at those
///   times. Two windows say when. Window A opens at the session's first paused
///   reading while the output holds and ends twice the depth and the tail
///   margin after the hold ends (a hold that ends inside it moves its end to
///   after its own resume); window B opens at a flush a reading decides and
///   ends as long after it, and no reading renews it. Inside either a reading
///   decides no seek flush, with one exception: a reading in window A that is
///   more than the slack behind the position of the paused reading that
///   opened it is a seek (a player that rewinds when it resumes), flushes, and
///   closes A and opens B. A track that restarts, repeats or stops is never
///   judged by that position. The first reading after a window whose
///   predecessor was read inside one is a seek only when more than the depth
///   and the slack from where the predecessor was going. A skip, a seek or a
///   fast forward the host sent, a track change in the middle of a track and
///   another session flush whatever the windows; those, a Stop, the session
///   gone, any discard (held or not), the end of the run and the mode that
///   switches the media off close both.
/// - A Stop that goes out while the media plays plays out quietly. Held sound
///   is dropped (and the hold ends) by a stop, a session that is gone, another
///   application's session, the end of the run and the mode that switches the
///   media off; a session that is gone in the middle of a track drops its
///   sound too, and one that ends at its end plays out.
struct CushionPlan: Equatable, Sendable {
    /// How long the guest has to answer the person's Pause with a paused
    /// state, in seconds.
    static let pauseAnswerBound = 3.0
    /// How far a session's position may be from where the last reading put it
    /// before it counts as a seek, in milliseconds.
    static let seekSlackMilliseconds: Int64 = 1500
    /// A pause or a track change within the cushion's depth plus this much of
    /// the track's end plays the sound out, in milliseconds.
    static let tailMarginMilliseconds: Int64 = 2000

    /// The output is held: the media was paused and its sound is kept.
    private(set) var held = false
    /// The person paused and the guest has not yet said paused; until it does
    /// (or `pauseAnswerBound` passes), a session that says playing is a
    /// reading from before the Pause.
    private(set) var awaitingGuest = false
    private var heldAt = 0.0
    /// The host's time at which the reading the plan holds was first seen
    /// (`seenFrame`): the position of a bridge reading, which carries no
    /// Android clock, counts on from there.
    private var seenAt = 0.0
    private var seenFrame: UInt32?
    /// When the host asked the guest to stop what played: the answer and the
    /// session's removal that follow are the end of that sound, which plays
    /// out.
    private var stoppedAt: Double?
    /// Window A: from the session's first paused reading while the output
    /// holds until `settle` after the hold ends. The guest counts the buffers it
    /// could not give the held output as presented, so a position read from
    /// its timestamp runs ahead of the sound by up to the sound held while the
    /// output holds, and again after the hold until that sound is heard.
    private var holdWindow: HoldWindow?
    /// Window B: the host's time at which it ends. It opens at a flush a
    /// reading decides and is never renewed: the sound that flush dropped
    /// makes the guest's next reading jump by as much, and that jump is no
    /// seek.
    private var flushWindowEnd: Double?
    /// The last reading was read inside a window: the one after it has the
    /// depth more to be a seek, for what it carries on from.
    private var lastReadInWindow = false

    private struct HoldWindow: Equatable, Sendable {
        /// How long the window outlasts a hold that ends in it, in seconds.
        /// A window whose time has passed is no window: a later one replaces
        /// it.
        let settle: Double
        /// The host's time at which the last hold that ended in it ended;
        /// nil while the output holds.
        var resumedAt: Double?
        /// The position of the paused reading that opened it: the held sound
        /// starts there. Nil once a track restarted.
        var pausedPositionMs: Int64?

        func contains(_ now: Double) -> Bool {
            resumedAt.map { now <= $0 + settle } ?? true
        }
    }

    /// How long the host's Stop is remembered for the session's answer and
    /// removal, in seconds.
    static let stopAnswerBound = 10.0

    /// What the host asked of the guest's media, the operation the machine
    /// accepted: the one decision of a command, a toggle or a queued wake.
    mutating func sent(_ op: AndroidMediaOp, at now: Double) -> [CushionCommand] {
        stoppedAt = op == .stop && !held ? now : nil
        switch op {
        case .pause:
            return hold(byPerson: true, at: now)
        case .play:
            return release(at: now)
        case .stop:
            // The sound plays out quietly; sound held for a pause is dropped.
            if held { return discard() }
            clearWindows()
            return []
        case .next, .previous, .fastForward, .rewind, .seek:
            clearWindows()
            return [.flush]
        }
    }

    /// A reading of the guest's session, from `old` (the one the host held)
    /// to `new`, `depthMilliseconds` being the cushion's depth.
    mutating func session(
        from old: MediaSession?, to new: MediaSession?, depthMilliseconds depth: Int, at now: Double
    ) -> [CushionCommand] {
        let tail = Int64(depth) + Self.tailMarginMilliseconds
        defer {
            note(new, at: now)
            lastReadInWindow = inWindow(at: now)
        }
        let stopped = stoppedAt.map { now - $0 <= Self.stopAnswerBound } ?? false
        guard let new else {
            // The session is gone. Sound held for a pause, and the sound of a
            // track that was cut off in the middle, is not for another
            // session; one that played to its end, or that the host stopped,
            // has its last seconds heard.
            stoppedAt = nil
            clearWindows()
            if held { return discard() }
            guard let old, !stopped, old.isPlaying || old.state == AndroidPlayback.paused,
                !Self.nearEnd(old, at: carried(old, at: now), within: tail)
            else { return [] }
            return [.flush]
        }
        var commands: [CushionCommand] = []
        guard let old, old.package == new.package else {
            // Another application's session replaces the one that played (or
            // the first one is read): its sound is not played on, and a Stop
            // was for the session it was sent to.
            stoppedAt = nil
            clearWindows()
            if old != nil { commands.append(.flush) }
            commands += release()
            return commands
        }
        // The session that answered the Stop with its stopped reading has
        // done with it.
        if new.state == AndroidPlayback.stopped { stoppedAt = nil }
        let position = carried(old, to: new, at: now)
        let ended = Self.nearEnd(old, at: position, within: tail)
        // What was stopped has no sound to cut: a Play after it starts afresh,
        // and a reading that stops (at its end or at 0) goes on to nothing.
        let continuing = old.isPlaying || old.state == AndroidPlayback.paused
        let goesOn = new.isPlaying || new.state == AndroidPlayback.paused
        // The track's timeline started over: where it was is no account of
        // where it is.
        var restarted = false
        if continuing, goesOn {
            if Self.trackChanged(old, new) {
                // A track that ended and went on to the next is no cut.
                restarted = true
                if !ended {
                    clearWindows()
                    commands.append(.flush)
                }
            } else if Self.startsNewTrack(old, new) {
                // A track of no known length has no end to tell a skip from
                // an advance by; a title that begins at the start is the next
                // track, not a seek of this one. A skip the host sent flushed
                // through `sent`.
                restarted = true
            } else if let paused = holdWindow?.pausedPositionMs, holdWindow?.contains(now) == true,
                Self.reads(new, after: old), !(ended && new.positionMs <= Self.seekSlackMilliseconds),
                new.positionMs < paused - Self.seekSlackMilliseconds
            {
                // A player that rewinds as it resumes: the held sound starts
                // at the paused reading's position, and nothing the guest
                // says in the window is behind it by more than the slack.
                holdWindow = nil
                flushWindowEnd = now + Self.settleSeconds(depth)
                commands.append(.flush)
            } else if Self.seeked(
                old, new, expected: position,
                slack: Self.seekSlackMilliseconds + (lastReadInWindow ? Int64(depth) : 0))
            {
                // The end of a track excuses its transition only: a jump
                // within the same track is a seek wherever it starts, but the
                // jump back to its start from inside its tail is a track that
                // repeats, and its last seconds play out.
                if ended && new.positionMs <= Self.seekSlackMilliseconds {
                    restarted = true
                } else {
                    commands += flushFromReading(at: now, depthMilliseconds: depth)
                }
            }
        }
        if new.state == AndroidPlayback.stopped { restarted = true }
        if restarted { holdWindow?.pausedPositionMs = nil }
        if new.isPlaying {
            if held, !awaitingGuest { commands += release(at: now) }
        } else {
            awaitingGuest = false
            if new.state == AndroidPlayback.paused {
                if !held, old.isPlaying { commands += hold(byPerson: false, at: now) }
            } else if held {
                // The guest stopped (or lost) what was paused: its sound is
                // not for a later Play.
                commands += discard()
            }
        }
        if held, new.state == AndroidPlayback.paused, new.positionMs >= 0 {
            if holdWindow?.contains(now) == true {
                // A second hold inside the window: the same window, and the
                // number of the first.
                holdWindow?.resumedAt = nil
            } else {
                holdWindow = HoldWindow(
                    settle: Self.settleSeconds(depth), resumedAt: nil, pausedPositionMs: new.positionMs)
            }
        }
        return commands
    }

    /// The person's Pause had `pauseAnswerBound` to be answered: a session that
    /// still says playing did not obey it.
    mutating func recheck(_ session: MediaSession?, at now: Double) -> [CushionCommand] {
        guard held, awaitingGuest, now >= heldAt + Self.pauseAnswerBound else { return [] }
        awaitingGuest = false
        guard session?.isPlaying == true else { return [] }
        return release(at: now)
    }

    /// The guest's run began, ended or restarted: nothing of what was held
    /// belongs to the next one.
    mutating func runEnded() -> [CushionCommand] {
        stoppedAt = nil
        return discard()
    }

    /// The media is no more the cushion's (the Keep media playing mode is
    /// off, a stop, a session that is gone): what it holds is dropped, and
    /// the hold ends, so that no Play finds sound that is no one's. What the
    /// windows kept of the sound before goes with it, held or not.
    mutating func discard() -> [CushionCommand] {
        clearWindows()
        guard held else { return [] }
        return [.flush] + release()
    }

    private mutating func clearWindows() {
        holdWindow = nil
        flushWindowEnd = nil
    }

    private func inWindow(at now: Double) -> Bool {
        holdWindow?.contains(now) == true || flushWindowEnd.map { now <= $0 } == true
    }

    /// A flush a reading decides: not inside a window, and it opens window B.
    /// The flushes the host asked for, a track change in the middle of a track,
    /// another session, a discard and the end of the run are not held back.
    private mutating func flushFromReading(at now: Double, depthMilliseconds depth: Int) -> [CushionCommand] {
        guard !inWindow(at: now) else { return [] }
        flushWindowEnd = now + Self.settleSeconds(depth)
        return [.flush]
    }

    private mutating func hold(byPerson: Bool, at now: Double) -> [CushionCommand] {
        guard !held else { return [] }
        held = true
        awaitingGuest = byPerson
        heldAt = now
        return [.hold]
    }

    private mutating func release(at now: Double? = nil) -> [CushionCommand] {
        awaitingGuest = false
        guard held else { return [] }
        held = false
        if let now, holdWindow?.contains(now) == true { holdWindow?.resumedAt = now }
        return [.resume]
    }

    /// How long a window lasts after the hold that ends in it or the flush
    /// that opens it: the held (or dropped) sound is heard within the depth,
    /// and a player that keeps its position from going back holds it that
    /// long again.
    private static func settleSeconds(_ depth: Int) -> Double {
        2 * Double(Int64(depth) + tailMarginMilliseconds) / 1000
    }

    // MARK: What a reading says

    /// The position of `session` when `ms` of Android's clock struck: its
    /// reading carried on at the rate it plays, or nil when it states none.
    private static func position(_ session: MediaSession, at ms: Int64) -> Int64? {
        guard session.positionMs >= 0 else { return nil }
        guard session.isPlaying, session.updatedMs > 0, ms > session.updatedMs else { return session.positionMs }
        let elapsed = Double(ms - session.updatedMs)
        return session.positionMs + Int64((elapsed * session.playbackRate).rounded())
    }

    /// Where `old` was going when `new` was read: by Android's clock when both
    /// carry it, else (the media bridge states none) by the host's clock from
    /// the time `old` was first seen.
    private func carried(_ old: MediaSession, to new: MediaSession, at now: Double) -> Int64? {
        if old.updatedMs > 0, new.updatedMs > 0 { return Self.position(old, at: new.updatedMs) }
        return carried(old, at: now)
    }

    /// The position of `old` at the host's time `now`.
    private func carried(_ old: MediaSession, at now: Double) -> Int64? {
        guard old.positionMs >= 0 else { return nil }
        guard old.isPlaying, old.updatedMs <= 0, now > seenAt else { return old.positionMs }
        return old.positionMs + Int64(((now - seenAt) * 1000 * old.playbackRate).rounded())
    }

    /// Remembers when the reading was first seen: a reading of a frame the
    /// plan has seen states no new position.
    private mutating func note(_ session: MediaSession?, at now: Double) {
        guard let session else {
            seenFrame = nil
            return
        }
        if session.frame == nil || session.frame != seenFrame {
            seenAt = now
            seenFrame = session.frame
        }
    }

    /// Whether the reading's track is within `tail` milliseconds of its end at
    /// `position`: a track whose length the host does not know has no end to be
    /// near.
    private static func nearEnd(_ session: MediaSession, at position: Int64?, within tail: Int64) -> Bool {
        guard session.durationMs > 0, let position else { return false }
        return session.durationMs - position <= tail
    }

    /// The track changed when what names it did: a new length alone is its
    /// metadata arriving late. A track of no known length has no end to tell
    /// a transition from a skip, and a radio changes its title with the sound
    /// going on: its names alone change nothing.
    private static func trackChanged(_ old: MediaSession, _ new: MediaSession) -> Bool {
        old.durationMs > 0 && renamed(old, new)
    }

    private static func renamed(_ old: MediaSession, _ new: MediaSession) -> Bool {
        old.title != new.title || old.artist != new.artist || old.album != new.album
    }

    /// A reading whose names changed and whose position is at the start (the
    /// seek's own tolerance) is a new track, never a seek of the old one.
    private static func startsNewTrack(_ old: MediaSession, _ new: MediaSession) -> Bool {
        renamed(old, new) && new.positionMs >= 0 && new.positionMs <= seekSlackMilliseconds
    }

    /// Whether `new` is a reading of its own: not the frame the plan holds, and
    /// not older by Android's clock than `old`.
    private static func reads(_ new: MediaSession, after old: MediaSession) -> Bool {
        if new.frame != nil, new.frame == old.frame { return false }
        if old.updatedMs > 0, new.updatedMs > 0, new.updatedMs < old.updatedMs { return false }
        return new.positionMs >= 0
    }

    /// Whether the new reading's position is more than `slack` from where the
    /// old one's was going.
    private static func seeked(_ old: MediaSession, _ new: MediaSession, expected: Int64?, slack: Int64) -> Bool {
        guard let expected, reads(new, after: old) else { return false }
        return abs(new.positionMs - expected) > slack
    }
}
