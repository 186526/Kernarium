// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// When the host tells the output's media cushion to hold, resume or flush:
/// the plan alone (`CushionPlan`), then through the machine that carries it
/// (`BackgroundMediaMachine`).
struct MediaCushionPlanTests {
    private static let depth = 3_000

    /// A track of `duration` ms read at Android's `updated` ms, `position` into
    /// it.
    private func track(
        _ title: String = "Tone", state: Int = AndroidPlayback.playing, position: Int64 = 60_000, updated: Int64 = 100_000,
        duration: Int64 = 240_000, package: String = "com.example.music"
    ) -> MediaSession {
        musicSession(
            package: package, state: state, title: title, positionMs: position, updatedMs: updated,
            durationMs: duration, source: .bridge)
    }

    private func read(
        _ plan: inout CushionPlan, _ old: MediaSession?, _ new: MediaSession?, at now: Double = 10
    ) -> [CushionCommand] {
        plan.session(from: old, to: new, depthMilliseconds: Self.depth, at: now)
    }

    // MARK: What the host asked

    @Test func aPauseHoldsAtOnceAndAPlayResumes() {
        var plan = CushionPlan()
        #expect(plan.sent(.pause, at: 1) == [.hold])
        #expect(plan.held && plan.awaitingGuest)
        #expect(plan.sent(.pause, at: 2) == [], "a second Pause holds nothing more")
        #expect(plan.sent(.play, at: 3) == [.resume])
        #expect(!plan.held && !plan.awaitingGuest)
        #expect(plan.sent(.play, at: 4) == [], "a Play of what is not held says nothing")
    }

    @Test func aSkipAndASeekFlushAndTouchNoHold() {
        for op: AndroidMediaOp in [.next, .previous, .fastForward, .rewind, .seek(positionMs: 90_000)] {
            var plan = CushionPlan()
            #expect(plan.sent(op, at: 1) == [.flush])
            #expect(!plan.held)
        }
        // A seek of a held cushion keeps the hold: the Play resumes the new sound.
        var plan = CushionPlan()
        _ = plan.sent(.pause, at: 1)
        #expect(plan.sent(.next, at: 2) == [.flush])
        #expect(plan.held)
    }

    @Test func aStopPlaysOutQuietlyAndDropsWhatIsHeld() {
        var plan = CushionPlan()
        #expect(plan.sent(.stop, at: 1) == [], "the sound of a stop is not cut")
        _ = plan.sent(.pause, at: 2)
        #expect(plan.sent(.stop, at: 3) == [.flush, .resume])
        #expect(!plan.held)
    }

    // MARK: What the guest's session says

    @Test func aPauseInTheMiddleOfATrackHoldsAndAPlayResumes() {
        var plan = CushionPlan()
        let playing = track()
        let paused = track(state: AndroidPlayback.paused, position: 70_000, updated: 110_000)
        #expect(read(&plan, playing, paused) == [.hold])
        #expect(plan.held && !plan.awaitingGuest)
        let again = track(position: 70_000, updated: 120_000)
        #expect(read(&plan, paused, again) == [.resume])
        #expect(!plan.held)
    }

    @Test func anActualPauseHoldsAlsoNearTheEndOfATrack() {
        var plan = CushionPlan()
        // 2 s from the end, inside the depth and the margin.
        let playing = track(position: 238_000)
        let paused = track(state: AndroidPlayback.paused, position: 239_500, updated: 101_500)
        #expect(read(&plan, playing, paused) == [.hold])
        #expect(plan.held)
        // A pause of a session that states no length holds as well.
        var unknown = CushionPlan()
        let first = musicSession(state: AndroidPlayback.playing, positionMs: 5_000, updatedMs: 100_000)
        let second = musicSession(state: AndroidPlayback.paused, positionMs: 6_000, updatedMs: 101_000)
        #expect(read(&unknown, first, second) == [.hold])
    }

    @Test func aStopOfAPlayingSessionPlaysOutAndOneOfAHeldSessionDropsItsSound() {
        var plan = CushionPlan()
        let stopped = track(state: AndroidPlayback.stopped, position: 70_000, updated: 110_000)
        #expect(read(&plan, track(), stopped) == [], "a stop that plays out is quiet")
        // A session that is held, and then reported stopped: its sound is not
        // for a later Play.
        var held = CushionPlan()
        let paused = track(state: AndroidPlayback.paused, position: 70_000, updated: 110_000)
        #expect(read(&held, track(), paused) == [.hold])
        let gone = track(state: AndroidPlayback.stopped, position: 70_000, updated: 120_000)
        #expect(read(&held, paused, gone) == [.flush, .resume])
        #expect(!held.held)
        #expect(read(&held, gone, track(position: 0, updated: 130_000)) == [], "a later Play finds nothing held")
    }

    @Test func aStopPlaysTheSoundOutThroughItsAnswerAndTheRemoval() {
        // The Stop goes out, the session reads stopped (at 0), then it goes.
        var plan = CushionPlan()
        #expect(plan.sent(.stop, at: 1) == [])
        let stopped = track(state: AndroidPlayback.stopped, position: 0, updated: 101_000)
        #expect(read(&plan, track(), stopped, at: 1.5) == [], "the stopped reading cuts nothing")
        #expect(read(&plan, stopped, nil, at: 2) == [], "nor does the removal")
        // The session goes without a stopped reading in between.
        var direct = CushionPlan()
        #expect(direct.sent(.stop, at: 1) == [])
        #expect(read(&direct, track(), nil, at: 2) == [])
        // A session the guest stopped by itself has no sound to cut either.
        var own = CushionPlan()
        let ownStop = track(state: AndroidPlayback.stopped, position: 100_000, updated: 101_000)
        #expect(read(&own, track(), ownStop, at: 2) == [])
        #expect(read(&own, ownStop, nil, at: 3) == [])
        // A Stop is for its session: once that session answers it, or another
        // one comes, the loss of the other is an unrelated loss.
        var answered = CushionPlan()
        #expect(answered.sent(.stop, at: 1) == [])
        let stoppedA = track(state: AndroidPlayback.stopped, position: 0, updated: 101_000)
        #expect(read(&answered, track(), stoppedA, at: 1.5) == [])
        let other = track(position: 10_000, updated: 106_000, package: "com.example.other")
        #expect(read(&answered, stoppedA, other, at: 2) == [.flush])
        #expect(read(&answered, other, nil, at: 6) == [.flush], "B lost in the middle of its track")
        var again = CushionPlan()
        #expect(again.sent(.stop, at: 1) == [])
        #expect(read(&again, track(), stoppedA, at: 1.5) == [])
        let playsAgain = track(position: 1_000, updated: 103_000)
        #expect(read(&again, stoppedA, playsAgain, at: 3) == [])
        #expect(read(&again, playsAgain, nil, at: 5) == [.flush], "the answered Stop is spent")
        var replacedAtOnce = CushionPlan()
        #expect(replacedAtOnce.sent(.stop, at: 1) == [])
        #expect(read(&replacedAtOnce, track(), other, at: 2) == [.flush])
        #expect(read(&replacedAtOnce, other, nil, at: 6) == [.flush])
        // A Stop nobody answered is not remembered for ever.
        var stale = CushionPlan()
        #expect(stale.sent(.stop, at: 1) == [])
        #expect(read(&stale, track(), nil, at: 1 + CushionPlan.stopAnswerBound + 1) == [.flush])
        // A session that is lost with no Stop sent, and a replacement, still drop.
        var lost = CushionPlan()
        #expect(read(&lost, track(), nil, at: 2) == [.flush])
        var replaced = CushionPlan()
        #expect(replaced.sent(.stop, at: 1) == [])
        #expect(read(&replaced, track(), track(package: "com.example.other"), at: 2) == [.flush])
    }

    @Test func aSeekTheSessionReportsFlushesOnce() {
        var plan = CushionPlan()
        let before = track(position: 60_000, updated: 100_000)
        // Ten seconds on in real time: where it should be is 70 s; it says 150 s.
        let sought = track(position: 150_000, updated: 110_000)
        #expect(read(&plan, before, sought) == [.flush])
        // The same position later says nothing.
        let later = track(position: 160_000, updated: 120_000)
        #expect(read(&plan, sought, later) == [])
        // A reading a little off is not a seek.
        let drift = track(position: 171_000, updated: 130_000)
        #expect(read(&plan, later, drift) == [])
    }

    /// A reading of the media bridge: no Android clock, a frame token.
    private func frame(
        _ token: UInt32, position: Int64, state: Int = AndroidPlayback.playing, title: String = "Tone",
        duration: Int64 = 240_000
    ) -> MediaSession {
        musicSession(
            state: state, title: title, positionMs: position, updatedMs: 0, durationMs: duration, source: .bridge,
            frame: token)
    }

    @Test func aSeekOnTheMediaBridgeFlushesAndANewLengthOfTheTrackDoesNot() {
        var plan = CushionPlan()
        let one = frame(1, position: 60_000)
        #expect(read(&plan, nil, one, at: 1) == [])
        // Two seconds on in the host's time the guest says 150 s: a seek.
        let sought = frame(2, position: 150_000)
        #expect(read(&plan, one, sought, at: 3) == [.flush])
        // The track's length corrected, its position where it was going.
        let corrected = frame(3, position: 152_500, duration: 241_000)
        #expect(read(&plan, sought, corrected, at: 5) == [], "a new length alone is no seek")
        // A reading of the frame the plan holds says nothing new.
        #expect(read(&plan, corrected, corrected, at: 9) == [])
        // A second seek, well after the first (the readings that follow a
        // flush are held back for a while, see the cascade row below).
        let ending = frame(4, position: 238_000)
        #expect(read(&plan, corrected, ending, at: 20) == [.flush], "from 167 s to 238 s in 15 s is a seek")
        // A track that ended and went on to the next flushes nothing.
        let following = frame(5, position: 0, title: "Next", duration: 180_000)
        #expect(read(&plan, ending, following, at: 22) == [], "the last seconds of a track are heard")
    }

    @Test func aTrackOfNoKnownLengthChangesItsNamesWithTheSoundGoingOn() {
        // A radio or a live stream: its title changes, its position goes on,
        // and it states no length.
        var plan = CushionPlan()
        let one = frame(1, position: 600_000, title: "Song A", duration: 0)
        #expect(read(&plan, nil, one, at: 1) == [])
        let two = frame(2, position: 610_000, title: "Song B", duration: 0)
        #expect(read(&plan, one, two, at: 11) == [], "a new title alone is no skip")
        // The same track with a length that is known does flush at a skip.
        var known = CushionPlan()
        let first = frame(1, position: 100_000, title: "Song A")
        #expect(read(&known, nil, first, at: 1) == [])
        #expect(read(&known, first, frame(2, position: 101_000, title: "Song B"), at: 2) == [.flush])
    }

    @Test func anAdvanceOfATrackOfNoKnownLengthStartsTheNextTrackAndFlushesNothing() {
        // Title A at 116 s, then title B at its start: the next track.
        var plan = CushionPlan()
        let one = frame(1, position: 116_000, title: "Song A", duration: 0)
        #expect(read(&plan, nil, one, at: 1) == [])
        let two = frame(2, position: 0, title: "Song B", duration: 0)
        #expect(read(&plan, one, two, at: 5) == [], "the next track is no seek of the last")
        // The same title jumping back is a seek, as is a new title that
        // starts somewhere in the middle.
        var same = CushionPlan()
        #expect(read(&same, nil, one, at: 1) == [])
        #expect(read(&same, one, frame(2, position: 0, title: "Song A", duration: 0), at: 5) == [.flush])
        var middle = CushionPlan()
        #expect(read(&middle, nil, one, at: 1) == [])
        #expect(read(&middle, one, frame(2, position: 30_000, title: "Song B", duration: 0), at: 5) == [.flush])
    }

    @Test func aJumpWithinTheSameTrackIsASeekAlsoInItsLastSeconds() {
        var plan = CushionPlan()
        let one = frame(1, position: 116_000, duration: 120_000)
        #expect(read(&plan, nil, one, at: 1) == [])
        // Two seconds on it is at 118 s of 120 s, inside the depth and its
        // margin: the track's end excuses a transition to the next track, not
        // a jump back to 30 s.
        let jumped = frame(2, position: 30_000, duration: 120_000)
        #expect(read(&plan, one, jumped, at: 3) == [.flush])
    }

    @Test func aTrackThatRepeatsPlaysOutItsTailAndOtherJumpsToItsStartAreSeeks() {
        // Repeat one at a depth of 3 s: inside the last depth + 2 s, a jump
        // back to the start is the loop, and the old sound plays out.
        var loop = CushionPlan()
        let tail = frame(1, position: 236_000)
        #expect(read(&loop, nil, tail, at: 1) == [])
        let again = frame(2, position: 0)
        #expect(read(&loop, tail, again, at: 3) == [], "the loop flushes nothing")
        // The same jump from the middle of the track is a seek.
        var middle = CushionPlan()
        let half = frame(1, position: 100_000)
        #expect(read(&middle, nil, half, at: 1) == [])
        #expect(read(&middle, half, frame(2, position: 0), at: 3) == [.flush])
        // A Previous the host sent from the tail flushes at once, the
        // operations' way; the reading that follows adds nothing.
        var previous = CushionPlan()
        #expect(read(&previous, nil, tail, at: 1) == [])
        #expect(previous.sent(.previous, at: 2) == [.flush])
        #expect(read(&previous, tail, again, at: 3) == [])
        // A track of no known length has no tail: its jump to the start is a
        // seek.
        var unknown = CushionPlan()
        let radio = frame(1, position: 236_000, duration: 0)
        #expect(read(&unknown, nil, radio, at: 1) == [])
        #expect(read(&unknown, radio, frame(2, position: 0, duration: 0), at: 3) == [.flush])
    }

    /// A run on a phone (media on, a cushion of 6 s): the player moved its
    /// session to the next track while the cushion still held about 6 s of the
    /// old one. The media bridge states no Android clock, so the old reading
    /// counts on from where the host first saw it; the guest had read 6.3 s of
    /// the 240 s track ahead of the host's clock while the cushion filled.
    @Test func aPlayersAdvanceToTheNextTrackWhileTheCushionHoldsTheOldOneFlushesNothing() {
        var plan = CushionPlan()
        let depth = 6_000
        func track(_ token: UInt32, _ title: String, position: Int64) -> MediaSession {
            musicSession(
                state: AndroidPlayback.playing, title: title, positionMs: position, updatedMs: 0,
                durationMs: 240_000, source: .bridge, frame: token)
        }
        let old = track(1, "Track A", position: 0)
        #expect(plan.session(from: nil, to: old, depthMilliseconds: depth, at: 0) == [])
        let next = track(2, "Track B", position: 0)
        #expect(
            plan.session(from: old, to: next, depthMilliseconds: depth, at: 233.7) == [],
            "6.3 s of the old track are left by the host's clock, within the depth and its margin")
        // The bound: a switch reported more than the depth plus 2 s before the
        // end of the track by the host's clock is a skip.
        var skipped = CushionPlan()
        #expect(skipped.session(from: nil, to: old, depthMilliseconds: depth, at: 0) == [])
        #expect(skipped.session(from: old, to: next, depthMilliseconds: depth, at: 231.9) == [.flush])
    }

    @Test func aSeekWhilePausedFlushesAndKeepsTheHold() {
        var plan = CushionPlan()
        let paused = track(state: AndroidPlayback.paused, position: 70_000, updated: 110_000)
        _ = read(&plan, track(), paused)
        let moved = track(state: AndroidPlayback.paused, position: 20_000, updated: 115_000)
        #expect(read(&plan, paused, moved) == [.flush])
        #expect(plan.held)
    }

    /// A held pause as the guest reports it: the paused session creeps toward
    /// the paused head while the output holds, the Play reads that head, and
    /// the reading after it is the heard sound again.
    @Test func theGuestsAccountAroundAHoldIsNoSeek() {
        var plan = CushionPlan()
        let playing = frame(1, position: 140_000)
        #expect(read(&plan, nil, playing, at: 0) == [])
        #expect(plan.sent(.pause, at: 3.6) == [.hold])
        let paused = frame(2, position: 143_592, state: AndroidPlayback.paused)
        #expect(read(&plan, playing, paused, at: 3.7) == [])
        let crept = frame(3, position: 144_574, state: AndroidPlayback.paused)
        #expect(read(&plan, paused, crept, at: 8.7) == [])
        let head = frame(4, position: 146_700, state: AndroidPlayback.paused)
        #expect(read(&plan, crept, head, at: 30) == [], "the paused head is no seek")
        #expect(plan.sent(.play, at: 40) == [.resume])
        let resumed = frame(5, position: 146_750)
        #expect(read(&plan, head, resumed, at: 40.2) == [])
        let heard = frame(6, position: 148_600)
        #expect(read(&plan, resumed, heard, at: 45.2) == [], "the sound plays on from where it paused")
        let later = frame(7, position: 158_600)
        #expect(read(&plan, heard, later, at: 55.2) == [])
        let sought = frame(8, position: 100_000)
        #expect(read(&plan, later, sought, at: 56) == [.flush], "once the held sound is heard, a seek flushes")
    }

    /// A player that publishes on its events only (a Media3 player): nothing
    /// while paused, a Play reading from its playback head, the next reading
    /// at its next pause.
    @Test func aPlayerThatReportsItsEventsOnlyIsJudgedByThePlayedTime() {
        var plan = CushionPlan()
        let playing = frame(1, position: 0)
        _ = read(&plan, nil, playing, at: 0)
        #expect(plan.sent(.pause, at: 34.4) == [.hold])
        let paused = frame(2, position: 34_209, state: AndroidPlayback.paused)
        #expect(read(&plan, playing, paused, at: 34.5) == [])
        #expect(plan.sent(.play, at: 42.5) == [.resume])
        let resumed = frame(3, position: 37_249)
        #expect(read(&plan, paused, resumed, at: 42.6) == [], "a Play read from the playback head")
        #expect(plan.sent(.pause, at: 67.6) == [.hold])
        let again = frame(4, position: 59_327, state: AndroidPlayback.paused)
        #expect(read(&plan, resumed, again, at: 67.7) == [], "the next pause is where the sound played to")
    }

    /// The readings of a phone run after a 30 s hold (host time in seconds from
    /// the Play), without the anchor: the first is the timestamp frozen at the
    /// head, and every later one is the guest's account jumping by the sound
    /// the flush before it dropped, five seconds apart. Judged one by one each
    /// flushes; the sound is dropped once.
    @Test func aFlushTheReadingsDecidedIsNotFollowedByTheJumpItCaused() {
        var plan = CushionPlan()
        let readings: [(Double, Int64)] = [
            (0.149, 65_237), (2.274, 65_237), (7.249, 72_235), (12.280, 80_212), (17.294, 88_150),
            (22.306, 96_128),
        ]
        var previous: MediaSession?
        var flushes: [Double] = []
        for (index, reading) in readings.enumerated() {
            let session = frame(UInt32(index + 1), position: reading.1)
            if !read(&plan, previous, session, at: 30.082 + reading.0).isEmpty { flushes.append(reading.0) }
            previous = session
        }
        #expect(flushes == [2.274], "one flush, at the frozen reading")
        // The pause that follows, and its reading, are no further cut.
        #expect(plan.sent(.pause, at: 55.181) == [.hold])
        let paused = frame(7, position: 101_931, state: AndroidPlayback.paused)
        #expect(read(&plan, previous, paused, at: 55.346) == [])
    }

    @Test func aFlushTheHostAsksForOrAnotherSessionCausesIsNotHeldBack() {
        var plan = CushionPlan()
        let one = frame(1, position: 60_000)
        _ = read(&plan, nil, one, at: 1)
        let sought = frame(2, position: 150_000)
        #expect(read(&plan, one, sought, at: 3) == [.flush])
        // Right after a flush the readings decided: a skip the host sends, a
        // session of another application, a discard and the end of the run.
        #expect(plan.sent(.next, at: 4) == [.flush])
        let other = track(position: 10_000, updated: 106_000, package: "com.example.other")
        #expect(read(&plan, sought, other, at: 5) == [.flush])
        #expect(plan.sent(.pause, at: 5.5) == [.hold])
        #expect(plan.runEnded() == [.flush, .resume])
    }

    @Test func theAnchorEndsOnceTheHeldSoundIsHeard() {
        var plan = CushionPlan()
        let playing = frame(1, position: 140_000)
        _ = read(&plan, nil, playing, at: 0)
        _ = plan.sent(.pause, at: 3.6)
        let paused = frame(2, position: 143_592, state: AndroidPlayback.paused)
        _ = read(&plan, playing, paused, at: 3.7)
        #expect(plan.sent(.play, at: 20) == [.resume])
        // Within the window a position that far ahead is the guest's account.
        let near = frame(3, position: 147_500)
        #expect(read(&plan, paused, near, at: 20.1) == [])
        // Past 2 x (3 s + 2 s) after the Play it is judged by the last
        // reading again: 4.5 s ahead of where that was going is a seek.
        let heard = frame(4, position: 154_000)
        #expect(read(&plan, near, heard, at: 31) == [])
        let jumped = frame(5, position: 163_500)
        #expect(read(&plan, heard, jumped, at: 36) == [.flush], "4.5 s ahead of 159 s")
    }

    @Test func aSeekTheHostSentAroundAHoldFlushesAtOnce() {
        var plan = CushionPlan()
        let playing = frame(1, position: 140_000)
        _ = read(&plan, nil, playing, at: 0)
        _ = plan.sent(.pause, at: 3.6)
        let paused = frame(2, position: 143_592, state: AndroidPlayback.paused)
        _ = read(&plan, playing, paused, at: 3.7)
        #expect(plan.sent(.seek(positionMs: 100_000), at: 5) == [.flush], "the anchor does not hold it back")
        #expect(plan.held)
    }

    @Test func aSeekAroundAHoldStillFlushes() {
        let cases: [(Int64, [CushionCommand])] = [(130_000, [.flush]), (143_000, []), (147_000, []), (149_100, [.flush])]
        for (position, commands) in cases {
            var plan = CushionPlan()
            let playing = frame(1, position: 140_000)
            _ = read(&plan, nil, playing, at: 0)
            _ = plan.sent(.pause, at: 3.6)
            let paused = frame(2, position: 143_592, state: AndroidPlayback.paused)
            _ = read(&plan, playing, paused, at: 3.7)
            let moved = frame(3, position: position, state: AndroidPlayback.paused)
            #expect(read(&plan, paused, moved, at: 8) == commands, "paused, then at \(position)")
            #expect(plan.held)
        }
        var plan = CushionPlan()
        let playing = frame(1, position: 140_000)
        _ = read(&plan, nil, playing, at: 0)
        _ = plan.sent(.pause, at: 3.6)
        let paused = frame(2, position: 143_592, state: AndroidPlayback.paused)
        _ = read(&plan, playing, paused, at: 3.7)
        _ = plan.sent(.play, at: 20)
        let resumed = frame(3, position: 143_600)
        #expect(read(&plan, paused, resumed, at: 20.1) == [])
        let back = frame(4, position: 120_000)
        #expect(read(&plan, resumed, back, at: 22) == [.flush], "a seek back right after the Play")
    }

    @Test func aTrackChangeInTheMiddleFlushesButANaturalOneDoesNot() {
        var plan = CushionPlan()
        // The person skipped in the guest's own controls.
        let first = track("One", position: 100_000)
        let next = track("Two", position: 0, updated: 105_000, duration: 200_000)
        #expect(read(&plan, first, next) == [.flush])
        // The track ended and the next began: its last seconds are heard.
        let ending = track("Two", position: 198_000, updated: 100_000, duration: 200_000)
        let following = track("Three", position: 0, updated: 102_500, duration: 180_000)
        #expect(read(&plan, ending, following) == [])
    }

    @Test func anotherApplicationsSessionFlushesAndEndsTheHold() {
        var plan = CushionPlan()
        _ = plan.sent(.pause, at: 1)
        let other = track(package: "com.example.other")
        #expect(read(&plan, track(), other) == [.flush, .resume])
        #expect(!plan.held)
    }

    @Test func theFirstSessionReadFlushesNothing() {
        var plan = CushionPlan()
        #expect(read(&plan, nil, track()) == [])
    }

    @Test func aSessionThatIsGoneDropsItsSoundUnlessItPlayedToItsEnd() {
        var held = CushionPlan()
        _ = held.sent(.pause, at: 1)
        #expect(read(&held, track(), nil) == [.flush, .resume])
        // One cut off in the middle of its track: its sound is no one's.
        var cut = CushionPlan()
        #expect(read(&cut, track(), nil) == [.flush])
        // The end of the last track is played out.
        var ended = CushionPlan()
        #expect(read(&ended, track(position: 239_000), nil) == [])
        // Another session that arrives after the gap flushes nothing more.
        #expect(read(&cut, nil, track(package: "com.example.other")) == [])
    }

    // MARK: A Pause the guest does not answer

    @Test func aReadingThatStillPlaysRightAfterThePauseIsFromBeforeIt() {
        var plan = CushionPlan()
        _ = plan.sent(.pause, at: 1)
        let stale = track(position: 61_000, updated: 101_000)
        #expect(read(&plan, track(), stale, at: 1.2) == [], "the pause is still on its way")
        #expect(plan.held)
        // The guest answers: a paused reading ends the wait, and a Play later resumes.
        let paused = track(state: AndroidPlayback.paused, position: 62_000, updated: 102_000)
        #expect(read(&plan, stale, paused, at: 1.5) == [])
        #expect(plan.held && !plan.awaitingGuest)
        let again = track(position: 62_000, updated: 110_000)
        #expect(read(&plan, paused, again, at: 9) == [.resume])
    }

    @Test func aPauseTheGuestNeverAnswersEndsAtItsBound() {
        var plan = CushionPlan()
        _ = plan.sent(.pause, at: 10)
        let playing = track()
        #expect(plan.recheck(playing, at: 11) == [], "not yet")
        #expect(plan.held)
        #expect(plan.recheck(playing, at: 10 + CushionPlan.pauseAnswerBound) == [.resume])
        #expect(!plan.held)
        // A guest that did answer by then leaves the hold alone.
        var answered = CushionPlan()
        _ = answered.sent(.pause, at: 10)
        let paused = track(state: AndroidPlayback.paused)
        _ = read(&answered, playing, paused, at: 10.5)
        #expect(answered.recheck(paused, at: 20) == [])
        #expect(answered.held)
    }

    // MARK: The run

    @Test func theEndOfTheRunDropsWhatIsHeldAndEndsTheHold() {
        var plan = CushionPlan()
        #expect(plan.runEnded() == [])
        _ = plan.sent(.pause, at: 1)
        #expect(plan.runEnded() == [.flush, .resume], "held sound does not play as the run ends")
        #expect(!plan.held)
    }
}

/// The machine carries the plan: only with a cushion, and only what the
/// person's command and the guest's session say.
struct MediaCushionMachineTests {
    private func machine(depth: Int) -> (BackgroundMediaMachine, BackgroundMediaMachine.Environment) {
        var machine = BackgroundMediaMachine()
        var env = BackgroundMediaMachine.Environment()
        env.cushionMilliseconds = depth
        env.mode = .media
        _ = machine.handle(.guestDidStart, env: env, at: 0)
        return (machine, env)
    }

    private func cushions(_ effects: [BackgroundMediaMachine.Effect]) -> [CushionCommand] {
        effects.compactMap { if case .cushion(let command) = $0 { command } else { nil } }
    }

    private func session(
        _ state: Int = AndroidPlayback.playing, position: Int64 = 60_000, updated: Int64 = 100_000,
        title: String = "Tone"
    ) -> MediaSession {
        musicSession(
            state: state, title: title, positionMs: position, updatedMs: updated, durationMs: 240_000, source: .bridge)
    }

    @Test func withNoCushionTheMachineSaysNothingToIt() {
        var (machine, env) = machine(depth: 0)
        let run = machine.runGeneration
        var effects = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        effects += machine.handle(.remote(.pause), env: env, at: 2)
        effects += machine.handle(.remote(.nextTrack), env: env, at: 3)
        #expect(cushions(effects).isEmpty)
        #expect(!effects.contains { if case .armTimer(.cushionCheck, _, _, _) = $0 { true } else { false } })
    }

    @Test func aPausePassedOnHoldsAndArmsTheAnswerTimer() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let effects = machine.handle(.remote(.pause), env: env, at: 2)
        #expect(cushions(effects) == [.hold])
        #expect(machine.armedTimers[.cushionCheck] != nil)
        // The guest answers: the wait ends.
        let paused = machine.handle(
            .mediaSession(session(AndroidPlayback.paused, position: 62_000, updated: 102_000), uptimeMs: 102_000, guestRun: run),
            env: env, at: 2.4)
        #expect(cushions(paused).isEmpty)
        #expect(machine.armedTimers[.cushionCheck] == nil)
        // A Play resumes at once.
        #expect(cushions(machine.handle(.remote(.play), env: env, at: 5)) == [.resume])
    }

    @Test func aPauseTheGuestDoesNotObeyEndsWhenItsTimerFires() throws {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        _ = machine.handle(.remote(.pause), env: env, at: 2)
        let token = try #require(machine.armedTimers[.cushionCheck])
        let effects = machine.handle(.timer(.cushionCheck, token: token), env: env, at: 2 + CushionPlan.pauseAnswerBound)
        #expect(cushions(effects) == [.resume])
    }

    @Test func aSkipFromTheLockScreenAndASeekTheSessionReportsFlushTwice() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        #expect(cushions(machine.handle(.remote(.nextTrack), env: env, at: 2)) == [.flush])
        let sought = session(position: 150_000, updated: 102_000)
        #expect(cushions(machine.handle(.mediaSession(sought, uptimeMs: 102_000, guestRun: run), env: env, at: 2.2)) == [.flush])
    }

    @Test func aCommandTheSessionDoesNotOfferFlushesNothing() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        let noSkip = musicSession(
            state: AndroidPlayback.playing, actions: [.play, .pause], title: "Tone", positionMs: 60_000,
            updatedMs: 100_000, durationMs: 240_000, source: .bridge)
        _ = machine.handle(.mediaSession(noSkip, uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let effects = machine.handle(.remote(.nextTrack), env: env, at: 2)
        #expect(!effects.contains { if case .dispatch = $0 { true } else { false } }, "nothing goes to the guest")
        #expect(cushions(effects).isEmpty, "and the cushion keeps its sound")
    }

    @Test func aStopTheMachineSentPlaysTheSoundOutThroughTheAnswerAndTheRemoval() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        let playing = musicSession(
            state: AndroidPlayback.playing, actions: [.play, .pause, .stop], title: "Tone", positionMs: 60_000,
            updatedMs: 100_000, durationMs: 240_000, source: .bridge)
        _ = machine.handle(.mediaSession(playing, uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let stop = machine.handle(.remote(.stop), env: env, at: 2)
        #expect(stop.contains { if case .dispatch(.stop, _) = $0 { true } else { false } }, "the guest is asked to stop")
        #expect(cushions(stop).isEmpty, "and the sound plays out")
        let stopped = musicSession(
            state: AndroidPlayback.stopped, actions: [.play], title: "Tone", positionMs: 0, updatedMs: 102_000,
            durationMs: 240_000, source: .bridge)
        #expect(cushions(machine.handle(.mediaSession(stopped, uptimeMs: 102_000, guestRun: run), env: env, at: 2.4)).isEmpty)
        #expect(cushions(machine.handle(.mediaSession(nil, uptimeMs: 103_000, guestRun: run), env: env, at: 3)).isEmpty)
    }

    @Test func switchingTheMediaOffDropsAHeldCushion() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        _ = machine.handle(.remote(.pause), env: env, at: 2)
        #expect(machine.cushion.held)
        env.mode = .pause
        let effects = machine.handle(.modeChanged, env: env, at: 3)
        #expect(cushions(effects).suffix(2) == [.flush, .resume], "no stale sound waits for a later Play")
        #expect(!machine.cushion.held)
    }

    /// The frames of the media bridge as the host applies them (no Android
    /// clock on the session, a token for the frame).
    private func bridgeSession(
        _ model: inout MediaBridgeModel, _ serial: UInt32, position: Int64, duration: Int64 = 240_000, at now: Double
    ) throws -> MediaSession {
        let playing = MediaBridgeNow.Playing(
            package: "com.example.music", state: AndroidPlayback.playing, positionMs: position, speed: 1,
            actions: MediaActions([.play, .pause, .skipToNext]).rawValue, usage: 1, contentType: 2, playbackType: 1,
            title: "Track", artist: "", album: "", durationMs: duration, artworkID: 0)
        _ = model.receive(.now(MediaBridgeNow(serial: serial, session: playing)), at: now)
        guard case .session(let value) = model.reading.outcome else { throw BridgeProbeError.unreadable }
        return try #require(value)
    }

    private enum BridgeProbeError: Error { case unreadable }

    @Test func aSeekOnTheShippingBridgeFlushesAndANewLengthDoesNot() throws {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        var bridge = MediaBridgeModel()
        let first = try bridgeSession(&bridge, 1, position: 60_000, at: 1)
        _ = machine.handle(.mediaSession(first, uptimeMs: nil, guestRun: run), env: env, at: 1)
        let sought = try bridgeSession(&bridge, 2, position: 150_000, at: 3)
        #expect(sought.updatedMs == 0, "the bridge states no Android clock")
        #expect(cushions(machine.handle(.mediaSession(sought, uptimeMs: nil, guestRun: run), env: env, at: 3)) == [.flush])
        let longer = try bridgeSession(&bridge, 3, position: 152_000, duration: 241_000, at: 5)
        #expect(cushions(machine.handle(.mediaSession(longer, uptimeMs: nil, guestRun: run), env: env, at: 5)).isEmpty,
            "a new length is no seek")
    }

    @Test func twoQuickTogglesAskTheGuestAndTheCushionTheSameThings() throws {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        var bridge = MediaBridgeModel()
        let session = try bridgeSession(&bridge, 1, position: 60_000, at: 1)
        _ = machine.handle(.mediaSession(session, uptimeMs: nil, guestRun: run), env: env, at: 1)
        _ = machine.handle(.audio(.outputStarted), env: env, at: 1.2)
        func ops(_ effects: [BackgroundMediaMachine.Effect]) -> [AndroidMediaOp] {
            effects.compactMap { if case .dispatch(let op, _) = $0 { op } else { nil } }
        }
        let first = machine.handle(.remote(.togglePlayPause), env: env, at: 4)
        #expect(ops(first) == [.pause])
        #expect(cushions(first) == [.hold])
        let second = machine.handle(.remote(.togglePlayPause), env: env, at: 4.1)
        #expect(ops(second) == [.play])
        #expect(cushions(second) == [.resume], "what goes to the guest is what the cushion does")
    }

    @Test func aCommandForAnotherCardIsNotTheCushions() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let other = RemoteCardBinding(package: "com.example.other", run: run)
        #expect(cushions(machine.handle(.remote(.pause, card: other), env: env, at: 2)).isEmpty)
    }

    @Test func aReadingOfAnEarlierRunIsNotTheCushions() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let stale = machine.handle(
            .mediaSession(session(position: 200_000, updated: 102_000), uptimeMs: 102_000, guestRun: run - 1),
            env: env, at: 2)
        #expect(cushions(stale).isEmpty)
    }

    @Test func theEndOfTheRunDropsAndResumesAHeldOutput() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        _ = machine.handle(.remote(.pause), env: env, at: 2)
        #expect(cushions(machine.handle(.guestDidEnd, env: env, at: 3)) == [.flush, .resume])
        #expect(!machine.cushion.held)
    }
}
