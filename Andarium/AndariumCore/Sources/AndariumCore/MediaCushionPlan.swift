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
/// - The first reading after a Play is the playback head, which counts the
///   sound the cushion held, and a flush drops sound the guest counted as
///   written: the next reading jumps by as much. So a reading is judged by
///   where the reading before it was going with the slack, and with the depth
///   more from the Play (ahead only, when the reading before it was seen
///   before the Play: a rewind is a seek) and from a flush a reading decided
///   (either way), for twice the depth and the tail margin by the time that
///   reading was first seen. A cached reread of a frame changes no time.
///   A paused reading while the output holds is judged against the playing
///   reading carried on only up to the hold, and one that waits (buffering,
///   connecting) stands still. A skip the host sent, a track change in the
///   middle of a track, another session, the session gone, a discard, a Stop,
///   the end of the run and the mode that switches the media off flush as
///   ever and forget the Play and the flush.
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
    /// The host's time at which the last hold ended by a Play or a playing
    /// reading: the guest's first reading after it is the playback head.
    private var resumedAt: Double?
    /// The host's time at which a reading last decided a flush: the sound it
    /// dropped makes the guest's next reading jump by as much. Only such a
    /// flush moves it.
    private var readingFlushedAt: Double?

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
            forgetEvents()
            return []
        case .next, .previous, .fastForward, .rewind, .seek:
            forgetEvents()
            return [.flush]
        }
    }

    /// A reading of the guest's session, from `old` (the one the host held)
    /// to `new`, `depthMilliseconds` being the cushion's depth.
    mutating func session(
        from old: MediaSession?, to new: MediaSession?, depthMilliseconds depth: Int, at now: Double
    ) -> [CushionCommand] {
        let tail = Int64(depth) + Self.tailMarginMilliseconds
        defer { note(new, at: now) }
        let stopped = stoppedAt.map { now - $0 <= Self.stopAnswerBound } ?? false
        guard let new else {
            // The session is gone. Sound held for a pause, and the sound of a
            // track that was cut off in the middle, is not for another
            // session; one that played to its end, or that the host stopped,
            // has its last seconds heard.
            stoppedAt = nil
            forgetEvents()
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
            forgetEvents()
            if old != nil { commands.append(.flush) }
            commands += release()
            return commands
        }
        // The session that answered the Stop with its stopped reading has
        // done with it.
        if new.state == AndroidPlayback.stopped { stoppedAt = nil }
        var position = carried(old, to: new, at: now)
        if held, new.state == AndroidPlayback.paused, old.isPlaying, old.updatedMs <= 0, heldAt > seenAt,
            old.positionMs >= 0
        {
            // The sound stopped when the hold began, whenever the guest says
            // so.
            position = old.positionMs + Int64(((heldAt - seenAt) * 1000 * old.playbackRate).rounded())
        }
        let ended = Self.nearEnd(old, at: position, within: tail)
        // What was stopped has no sound to cut: a Play after it starts afresh,
        // and a reading that stops (at its end or at 0) goes on to nothing.
        let continuing = old.isPlaying || old.state == AndroidPlayback.paused
        let goesOn = new.isPlaying || new.state == AndroidPlayback.paused
        if continuing, goesOn {
            if Self.trackChanged(old, new) {
                // A track that ended and went on to the next is no cut.
                if !ended {
                    forgetEvents()
                    commands.append(.flush)
                }
            } else if Self.startsNewTrack(old, new) {
                // A track of no known length has no end to tell a skip from
                // an advance by; a title that begins at the start is the next
                // track, not a seek of this one. A skip the host sent flushed
                // through `sent`.
            } else if Self.seeked(old, new, expected: position, bounds: seekBounds(depthMilliseconds: depth, at: now)) {
                // The end of a track excuses its transition only: a jump
                // within the same track is a seek wherever it starts, but the
                // jump back to its start from inside its tail is a track that
                // repeats, and its last seconds play out.
                if !(ended && new.positionMs <= Self.seekSlackMilliseconds) {
                    readingFlushedAt = now
                    commands.append(.flush)
                }
            }
        }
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
    /// the hold ends, so that no Play finds sound that is no one's.
    mutating func discard() -> [CushionCommand] {
        forgetEvents()
        guard held else { return [] }
        return [.flush] + release()
    }

    private mutating func forgetEvents() {
        resumedAt = nil
        readingFlushedAt = nil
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
        if let now { resumedAt = now }
        return [.resume]
    }

    /// How long after a Play or a flush the guest's account may be off by the
    /// depth: what the cushion held (or dropped) is heard within the depth,
    /// and a player that keeps its position from going back holds it that
    /// long again.
    private static func settleSeconds(_ depth: Int) -> Double {
        2 * Double(Int64(depth) + tailMarginMilliseconds) / 1000
    }

    /// How far a reading may be behind and ahead of where the reading before
    /// it was going, in milliseconds, before it is a seek. The slack, and the
    /// depth more after a Play or a flush: after a Play ahead only when the
    /// reading before was seen before it (the first reading after the Play is
    /// the head, which leads), else both ways.
    private func seekBounds(depthMilliseconds depth: Int, at now: Double) -> (behind: Int64, ahead: Int64) {
        var behind = Self.seekSlackMilliseconds
        var ahead = behind
        let wider = Int64(depth) + Self.seekSlackMilliseconds
        for event in [resumedAt, readingFlushedAt] {
            guard let event, now >= event, seenAt <= event + Self.settleSeconds(depth) else { continue }
            ahead = wider
            if seenAt >= event { behind = wider }
        }
        return (behind, ahead)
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

    /// Whether the new reading's position is not where the old one's was going.
    private static func seeked(
        _ old: MediaSession, _ new: MediaSession, expected: Int64?, bounds: (behind: Int64, ahead: Int64)
    ) -> Bool {
        // A reading of the frame the plan holds says nothing new.
        if new.frame != nil, new.frame == old.frame { return false }
        guard let expected, new.positionMs >= 0 else { return false }
        if old.updatedMs > 0, new.updatedMs > 0, new.updatedMs < old.updatedMs { return false }
        let ahead = new.positionMs - expected
        return ahead < -bounds.behind || ahead > bounds.ahead
    }
}
