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
/// from what the person asks of the media (the Lock Screen and Control Center
/// commands) and what the guest's own session says. Like the rest of the
/// policy it is a pure value: nothing here calls the runtime, a timer or the
/// clock.
///
/// The cushion holds seconds of sound the guest was told is played, so a
/// pause that waited for the guest to stop writing would be heard seconds
/// late, and a seek or a track change would play the old sound first. The
/// rules, which `BackgroundMediaMachine` asks at every input while the output
/// keeps a cushion:
///
/// - A Pause the person gives holds at once, and a Play (or a toggle of what
///   does not play) resumes at once. The guest's session answers the Pause
///   with a paused state; a session that still says playing after
///   `pauseAnswerBound` is a Pause the guest did not obey, and the hold ends
///   (`recheck`), so a refused Pause never leaves the output silent.
/// - A session that goes from playing to paused in the middle of a track holds
///   too, whoever paused it (the guest's own controls, a call, an interruption
///   the policy answered), and one that plays again resumes. A pause in the
///   last seconds of a track, and a stop, hold nothing: the sound plays out.
/// - A skip, a seek and a stop from the person flush at once; a session that
///   reports a seek (its position is not where the last reading put it), a
///   track change in the middle of a track or another session flushes again,
///   because the guest wrote more of the old sound while the command was on its
///   way. A track that ended and went on to the next flushes nothing: its last
///   seconds are heard.
/// - A session that ends while held ends the hold and drops the sound (it
///   belongs to a session that is gone); one that ends while playing is
///   played out. The end of the run ends the hold.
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

    /// What the person asked of the media (`togglePlays`: whether a toggle
    /// plays what is paused, or pauses what plays).
    mutating func person(_ command: RemoteCommand, togglePlays: Bool, at now: Double) -> [CushionCommand] {
        switch command {
        case .pause:
            return hold(byPerson: true, at: now)
        case .play:
            return release()
        case .togglePlayPause:
            return togglePlays ? release() : hold(byPerson: true, at: now)
        case .stop:
            // The sound stops now; nothing of it is kept for a Play.
            return [.flush] + release()
        case .nextTrack, .previousTrack, .skipForward, .skipBackward, .changePlaybackPosition:
            return [.flush]
        }
    }

    /// A reading of the guest's session, from `old` (the one the host held)
    /// to `new`, `depthMilliseconds` being the cushion's depth.
    mutating func session(
        from old: MediaSession?, to new: MediaSession?, depthMilliseconds depth: Int, at now: Double
    ) -> [CushionCommand] {
        guard let new else {
            // The session is gone. What it held is not for another, but one
            // that played to its end has its last seconds heard.
            guard held else { return [] }
            return [.flush] + release()
        }
        var commands: [CushionCommand] = []
        guard let old, old.package == new.package else {
            // Another application's session replaces the one that played (or
            // the first one is read): its sound is not played on.
            if old != nil { commands.append(.flush) }
            commands += release()
            return commands
        }
        let tail = Int64(depth) + Self.tailMarginMilliseconds
        let ended = Self.nearEnd(old, at: new.updatedMs, within: tail)
        if (Self.trackChanged(old, new) || Self.seeked(old, new)) && !ended {
            commands.append(.flush)
        }
        if new.isPlaying {
            if held, !awaitingGuest { commands += release() }
        } else {
            awaitingGuest = false
            if !held, old.isPlaying, new.state == AndroidPlayback.paused,
               !Self.nearEnd(new, at: new.updatedMs, within: tail), Self.knowsPosition(new) {
                commands += hold(byPerson: false, at: now)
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
        return release()
    }

    /// The guest's run began, ended or restarted: nothing of what was held
    /// belongs to the next one.
    mutating func runEnded() -> [CushionCommand] {
        release()
    }

    private mutating func hold(byPerson: Bool, at now: Double) -> [CushionCommand] {
        guard !held else { return [] }
        held = true
        awaitingGuest = byPerson
        heldAt = now
        return [.hold]
    }

    private mutating func release() -> [CushionCommand] {
        awaitingGuest = false
        guard held else { return [] }
        held = false
        return [.resume]
    }

    // MARK: What a reading says

    /// Whether the reading states a position and a duration: a pause is held
    /// only where the host can tell the middle of a track from its end.
    private static func knowsPosition(_ session: MediaSession) -> Bool {
        session.positionMs >= 0 && session.durationMs > 0
    }

    /// The session's position when `ms` of Android's clock struck: its reading
    /// carried on at the rate it plays, or nil when it states none.
    private static func position(_ session: MediaSession, at ms: Int64) -> Int64? {
        guard session.positionMs >= 0 else { return nil }
        guard session.isPlaying, session.updatedMs > 0, ms > session.updatedMs else { return session.positionMs }
        let elapsed = Double(ms - session.updatedMs)
        return session.positionMs + Int64((elapsed * session.playbackRate).rounded())
    }

    /// Whether the reading's track is within `tail` milliseconds of its end at
    /// `ms`: a track whose length the host does not know has no end to be
    /// near.
    private static func nearEnd(_ session: MediaSession, at ms: Int64, within tail: Int64) -> Bool {
        guard session.durationMs > 0, let position = position(session, at: ms) else { return false }
        return session.durationMs - position <= tail
    }

    private static func trackChanged(_ old: MediaSession, _ new: MediaSession) -> Bool {
        old.title != new.title || old.artist != new.artist || old.album != new.album
            || old.durationMs != new.durationMs
    }

    /// Whether the new reading's position is not where the old one's was going.
    private static func seeked(_ old: MediaSession, _ new: MediaSession) -> Bool {
        guard new.updatedMs > 0, old.updatedMs > 0, new.updatedMs >= old.updatedMs,
              let expected = position(old, at: new.updatedMs), new.positionMs >= 0
        else { return false }
        return abs(new.positionMs - expected) > seekSlackMilliseconds
    }
}
