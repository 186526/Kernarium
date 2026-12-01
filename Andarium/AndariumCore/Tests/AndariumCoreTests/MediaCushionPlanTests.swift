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
        // A second seek, well after the first.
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

    // MARK: Around a Play and after a flush

    /// A guest's session as the media bridge states it (no Android clock, a
    /// frame token for each reading) read at the host's time, and the host's
    /// time of each flush the plan answered with.
    private struct Replay {
        var plan = CushionPlan()
        private(set) var flushes: [Double] = []
        private var previous: MediaSession?
        private var token: UInt32 = 0

        mutating func read(
            _ at: Double, _ position: Int64, state: Int = AndroidPlayback.playing, title: String = "A",
            duration: Int64 = 0, speed: Double = 1, package: String = "com.example.music"
        ) {
            token += 1
            let session = musicSession(
                package: package, state: state, title: title, positionMs: position, updatedMs: 0, speed: speed,
                durationMs: duration, source: .bridge, frame: token)
            record(plan.session(from: previous, to: session, depthMilliseconds: MediaCushionPlanTests.depth, at: at), at)
            previous = session
        }

        /// The reading the plan holds, read again: the same frame.
        mutating func reread(_ at: Double) {
            guard let previous else { return }
            record(plan.session(from: previous, to: previous, depthMilliseconds: MediaCushionPlanTests.depth, at: at), at)
        }

        /// A reading every `step` seconds from `from` up to `to`, the position
        /// going on from `position` at the speed.
        mutating func steady(
            _ from: Double, _ to: Double, _ position: Int64, step: Double = 1, title: String = "A",
            duration: Int64 = 0, speed: Double = 1
        ) {
            var at = from
            while at < to - 1e-9 {
                let moved = Int64(((at - from) * 1000 * speed).rounded())
                read(at, position + moved, title: title, duration: duration, speed: speed)
                at += step
            }
        }

        mutating func paused(_ at: Double, _ position: Int64, title: String = "A", duration: Int64 = 0) {
            read(at, position, state: AndroidPlayback.paused, title: title, duration: duration)
        }

        mutating func sent(_ op: AndroidMediaOp, at: Double) {
            record(plan.sent(op, at: at), at)
        }

        /// The session is gone; the reading the plan holds stays the one the
        /// next one is judged against only when `keeping` (what the machine
        /// does not do: the plan alone is asked here).
        mutating func gone(at: Double, keeping: Bool = false) {
            record(plan.session(from: previous, to: nil, depthMilliseconds: MediaCushionPlanTests.depth, at: at), at)
            if !keeping { previous = nil }
        }

        mutating func discard(at: Double) {
            record(plan.discard(), at)
        }

        mutating func runEnded(at: Double) {
            record(plan.runEnded(), at)
        }

        private mutating func record(_ commands: [CushionCommand], _ at: Double) {
            if commands.contains(.flush) { flushes.append(at) }
        }
    }

    /// The shape of a pause on the image the rule is for: the Pause at `pause`
    /// (the sound and the position stop at `position`), the paused reading
    /// `ack` s later, the Play at `play`, the head reading (`head` ms past the
    /// paused one) 0.2 s after it, and a reading every `step` s up to `after`
    /// s after the Play that is where the sound is.
    private func hold(
        _ r: inout Replay, pause: Double, position: Int64, play: Double, head: Int64 = 3_000, ack: Double = 0.2,
        step: Double = 5, after: Double = 30, title: String = "A", duration: Int64 = 0
    ) {
        r.sent(.pause, at: pause)
        r.paused(pause + ack, position, title: title, duration: duration)
        r.sent(.play, at: play)
        r.read(play + 0.2, position + head + 200, title: title, duration: duration)
        var at = play + 0.2 + step
        while at < play + after {
            r.read(at, position + Int64(((at - play) * 1000).rounded()), title: title, duration: duration)
            at += step
        }
    }

    // The head after a Play, and what a flush dropped

    /// The pause cycles recorded on the image that counts only the frames it
    /// wrote (the cushion on at 3 s, then off): the Pause at 0, the readings
    /// from then on at the host's time, the Play at `play`. A paused reading
    /// repeats its position while held: the long holds keep the first two and
    /// the last. The first reading after the Play is the playback head. An
    /// event-only player has no reading before its Pause; one a second before
    /// primes the plan.
    private struct Cycle {
        let name: String
        let play: Double
        /// Whether the plan of that image flushed at the head reading, so
        /// that the readings after it carry the sound that flush dropped.
        let flushedAtHead: Bool
        let readings: [(Double, Int64)]
    }

    private static let cycles: [Cycle] = [
        Cycle(name: "off rig 8 s", play: 8.19, flushedAtHead: false, readings: [
            (-8.81, 23_765), (-3.77, 28_757), (0.28, 32_767), (1.21, 32_981), (6.19, 32_981), (8.38, 32_981),
            (11.21, 35_797), (16.24, 40_831), (21.36, 45_866), (26.32, 50_858), (31.40, 55_893)]),
        Cycle(name: "off rig 30 s", play: 30.15, flushedAtHead: false, readings: [
            (-7.05, 50_858), (-1.96, 55_893), (0.22, 58_111), (3.01, 58_367), (28.01, 58_367), (30.36, 58_367),
            (33.04, 61_013), (38.03, 66_047), (43.09, 71_039), (48.11, 76_074), (53.15, 81_066)]),
        Cycle(name: "off rig 90 s", play: 90.15, flushedAtHead: false, readings: [
            (-7.20, 76_074), (-2.16, 81_066), (0.21, 83_455), (2.86, 83_711), (87.98, 83_711), (90.36, 83_711),
            (93.04, 86_271), (97.91, 91_263), (102.95, 96_298), (107.98, 101_290), (113.02, 106_325)]),
        Cycle(name: "off event-only 8 s", play: 8.15, flushedAtHead: false, readings: [
            (-1.00, 32_832), (0.13, 33_832), (8.33, 33_878)]),
        Cycle(name: "off event-only 30 s", play: 30.16, flushedAtHead: false, readings: [
            (-1.00, 58_148), (0.18, 59_148), (30.41, 59_222)]),
        Cycle(name: "off event-only 90 s", play: 90.16, flushedAtHead: false, readings: [
            (-1.00, 83_230), (0.25, 84_230), (90.43, 84_230)]),
        Cycle(name: "3 s rig 8 s", play: 8.18, flushedAtHead: true, readings: [
            (-8.62, 23_594), (-3.52, 28_586), (0.18, 32_255), (1.42, 32_256), (6.52, 32_256), (8.37, 35_455),
            (11.46, 38_314), (16.54, 43_348), (21.49, 48_340), (26.59, 53_375), (31.53, 58_367)]),
        Cycle(name: "3 s rig 30 s", play: 30.14, flushedAtHead: true, readings: [
            (-6.77, 53_375), (-1.83, 58_367), (0.18, 60_287), (3.27, 60_288), (28.30, 60_288), (30.31, 63_487),
            (33.24, 66_218), (38.33, 71_252), (43.26, 76_287), (48.36, 81_279), (53.30, 86_314)]),
        Cycle(name: "3 s rig 90 s", play: 90.14, flushedAtHead: true, readings: [
            (-6.94, 81_279), (-2.00, 86_314), (0.16, 88_319), (3.10, 88_320), (88.27, 88_320), (90.42, 91_520),
            (93.35, 94_251), (98.27, 99_286), (103.36, 104_319), (108.29, 109_312), (113.35, 114_346)]),
        Cycle(name: "3 s event-only 8 s", play: 8.17, flushedAtHead: true, readings: [
            (-1.00, 32_503), (0.27, 33_503), (8.42, 36_396)]),
        Cycle(name: "3 s event-only 30 s", play: 30.15, flushedAtHead: true, readings: [
            (-1.00, 60_525), (0.18, 61_525), (30.30, 64_470)]),
        Cycle(name: "3 s event-only 90 s", play: 90.15, flushedAtHead: true, readings: [
            (-1.00, 88_597), (0.20, 89_597), (90.39, 92_502), (114.57, 116_711)]),
    ]

    /// The flushes of a cycle's readings through the plan; with `deflushed`,
    /// the readings after the head moved back by the sound the flush at the
    /// head dropped (what they say when nothing is flushed there).
    private func flushes(of cycle: Cycle, deflushed: Bool) -> [Double] {
        var r = Replay()
        var pauseSent = false
        var playSent = false
        var pausedPosition: Int64 = 0
        var shift: Int64 = 0
        for (t, position) in cycle.readings {
            if t > 0, !pauseSent {
                r.sent(.pause, at: 100)
                pauseSent = true
            }
            if t > cycle.play, !playSent {
                r.sent(.play, at: 100 + cycle.play)
                playSent = true
                if deflushed, cycle.flushedAtHead {
                    shift = position - (pausedPosition + Int64(((t - cycle.play) * 1000).rounded()))
                    r.read(100 + t, position)
                    continue
                }
            }
            let paused = t > 0 && t < cycle.play
            if paused { pausedPosition = position }
            r.read(100 + t, position - shift, state: paused ? AndroidPlayback.paused : AndroidPlayback.playing)
        }
        return r.flushes
    }

    @Test func theRecordedPauseCyclesAreNoSeek() {
        for cycle in Self.cycles {
            #expect(flushes(of: cycle, deflushed: false) == [], "\(cycle.name) as recorded")
            if cycle.flushedAtHead {
                #expect(flushes(of: cycle, deflushed: true) == [], "\(cycle.name) with no flush at the head")
            }
        }
    }

    @Test func theHeadReadingAfterAPlayIsNoSeek() {
        // Three holds of 8, 30 and 90 s on a player that reads every 5 s.
        var r = Replay()
        r.steady(0, 20, 10_000, step: 5)
        hold(&r, pause: 20, position: 30_000, play: 28)
        hold(&r, pause: 60, position: 62_000, play: 90)
        hold(&r, pause: 130, position: 102_000, play: 220)
        #expect(r.flushes == [])
    }

    @Test func anEventOnlyPlayersHeadAndItsNextReadingAtThePauseAreNoSeek() {
        // Readings at the Pause and the Play only: the head 2.75 s past the
        // paused reading, then the next reading at the next Pause.
        var r = Replay()
        r.steady(0, 1, 10_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 19_000)
        r.sent(.play, at: 18)
        r.read(18.2, 21_750)
        r.sent(.pause, at: 43)
        r.paused(43.2, 43_900)
        r.sent(.play, at: 73)
        r.read(73.2, 46_650)
        r.sent(.pause, at: 98)
        r.paused(98.2, 68_800)
        #expect(r.flushes == [])
    }

    @Test func aCachedRereadOfTheHeadFrameDoesNotMakeItANewReading() {
        // The player's poll reads the head frame again every 10 s, and the
        // next fresh reading is at the next Pause.
        var events = Replay()
        events.steady(0, 1, 10_000)
        events.sent(.pause, at: 10)
        events.paused(10.2, 19_000)
        events.sent(.play, at: 18)
        events.read(18.25, 21_750)
        for at in [28.25, 38.25] { events.reread(at) }
        events.sent(.pause, at: 48)
        events.paused(48.25, 49_000)
        #expect(events.flushes == [])
        // The head at 63 s, read again at 20.25 and 30.25 s, and the Pause
        // where the sound is, at 80 s.
        var poll = Replay()
        poll.steady(0, 10, 50_000, step: 10)
        poll.sent(.pause, at: 10)
        poll.paused(10.2, 60_000)
        poll.sent(.play, at: 20)
        poll.read(20.25, 63_000)
        poll.reread(30.25)
        poll.sent(.pause, at: 40)
        poll.paused(40.25, 80_000)
        #expect(poll.flushes == [])
    }

    /// The cushion flushed by a guest seek drops sound the guest counted as
    /// written: the next reading is that far ahead of where the old one was
    /// going, once, and then steady.
    @Test func aFlushTheReadingsDecidedIsNotFollowedByTheJumpItCaused() {
        var r = Replay()
        for k in 0..<4 { r.read(5.0 * Double(k), 10_000 + 5_000 * Int64(k)) }
        r.read(20, 90_000)
        r.read(25, 98_000)  // 5 s on, and the 3 s the flush dropped
        for k in 1..<6 { r.read(25 + 5.0 * Double(k), 98_000 + 5_000 * Int64(k)) }
        #expect(r.flushes == [20])
        r.read(60, 200_000)
        #expect(r.flushes == [20, 60], "a seek after it flushes")
        // The same with a poll that reads the frame of the seek again, and
        // the jump arriving at 31 s.
        var poll = Replay()
        poll.steady(0, 20, 30_000, step: 10)
        poll.read(20, 90_000)
        poll.reread(30)
        poll.read(31, 104_000)
        poll.steady(36, 60, 109_000, step: 5)
        #expect(poll.flushes == [20])
    }

    @Test func aPausedFrameThatComesLateIsJudgedAtTheMomentOfThePause() {
        var r = Replay()
        r.steady(0, 10, 50_000, step: 0.5)
        r.sent(.pause, at: 10)
        r.paused(12.25, 60_000)  // 2.25 s late, where the sound stopped
        r.sent(.play, at: 20)
        r.read(20.2, 63_200)
        r.steady(25.2, 40, 65_200, step: 5)
        #expect(r.flushes == [])
    }

    @Test func aPausedFrameAtNoPositionIsNoReading() {
        var r = Replay()
        r.steady(0, 10, 50_000, step: 0.5)
        r.sent(.pause, at: 10)
        r.paused(10.2, -1)
        r.sent(.play, at: 20)
        r.read(20.2, 63_000)
        r.read(24.2, 64_000)  // the head's 3 s corrected
        r.steady(29.2, 40, 69_000, step: 5)
        #expect(r.flushes == [])
    }

    @Test func aShortCueThatWrapsAroundAPauseIsNoSeek() {
        // A 4 s cue paused at 3.7 s, resumed, wrapping to 0 and its length
        // updated by a millisecond.
        var r = Replay()
        r.steady(0, 3.5, 0, step: 0.5, duration: 4_000)
        r.sent(.pause, at: 3.7)
        r.paused(3.8, 3_700, duration: 4_000)
        r.sent(.play, at: 8)
        r.read(8.2, 3_700, duration: 4_000)
        r.read(8.6, 0, duration: 4_000)
        r.read(10.3, 1_700, duration: 4_001)
        r.steady(11, 30, 2_400, duration: 4_001)
        #expect(r.flushes == [])
    }

    @Test func aRewindWhileHeldFlushesAndSoDoesASeekAtThePlay() {
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.paused(12, 55_000)  // 5 s back
        r.paused(13, 54_000)  // and 1 s more
        r.sent(.play, at: 41)
        r.read(41.2, 84_000)  // 30 s on at the Play
        r.steady(42.2, 60, 85_000)
        #expect(r.flushes == [12, 41.2])
    }

    @Test func aRewindAtThePlayReadingIsASeekBeyondTheSlack() {
        let cases: [(Int64, [Double])] = [(5_000, [18.2]), (2_000, [18.2]), (1_500, []), (1_000, [])]
        for (back, flushes) in cases {
            var r = Replay()
            r.steady(0, 10, 50_000, step: 5)
            r.sent(.pause, at: 10)
            r.paused(10.2, 60_000)
            r.sent(.play, at: 18)
            r.read(18.2, 60_000 - back)
            r.steady(23.2, 40, 60_000 - back + 5_000, step: 5)
            #expect(r.flushes == flushes, "\(back) ms back at the Play reading")
        }
    }

    @Test func aRewindWhileHeldIsASeek() {
        for back: Int64 in [5_000, 2_000] {
            var r = Replay()
            r.steady(0, 10, 50_000, step: 5)
            r.sent(.pause, at: 10)
            r.paused(10.2, 60_000)
            r.paused(12, 60_000 - back)
            r.sent(.play, at: 18)
            r.read(18.2, 60_000 - back + 3_200)
            r.steady(23.2, 40, 60_000 - back + 5_000, step: 5)
            #expect(r.flushes == [12], "\(back) ms back while held")
        }
    }

    @Test func aGuestSeekAfterAPlayFlushesWhenItIsBeyondWhatTheHeadLeadsBy() {
        // A forward seek of the guest's, 3 s and 15 s after a Play: the head
        // reading leads by the depth, so the first seconds miss one of 3 and
        // 5 s (the old sound plays up to the depth first, nothing is lost).
        let cases: [(Int64, Double, [Double])] = [
            (3_000, 3, []), (5_000, 3, []), (60_000, 3, [21]),
            (3_000, 15, [33]), (5_000, 15, [33]), (60_000, 15, [33]),
        ]
        for (ahead, after, flushes) in cases {
            var r = Replay()
            r.steady(0, 10, 50_000, step: 5)
            hold(&r, pause: 10, position: 60_000, play: 18, after: after - 0.5)
            r.read(18 + after, 60_000 + Int64(after * 1000) + ahead)
            r.steady(23 + after, 45 + after, 65_000 + Int64(after * 1000) + ahead, step: 5)
            #expect(r.flushes == flushes, "\(ahead) ms ahead, \(after) s after a Play")
        }
    }

    @Test func aDoublePressAndAPauseRightAfterAPlayAreNoSeek() {
        // The Pause and the Play half a second apart with no paused frame,
        // the head at the first Play.
        var press = Replay()
        press.steady(0, 10, 50_000)
        press.sent(.pause, at: 10)
        press.paused(10.2, 60_000)
        press.sent(.play, at: 15)
        press.read(15.2, 63_200)
        press.steady(16.2, 21.2, 61_200)
        press.sent(.pause, at: 21.3)
        press.sent(.play, at: 21.8)
        press.read(22, 66_800)
        press.steady(27, 40, 71_800, step: 5)
        #expect(press.flushes == [])
        // A Pause a second after the Play: the head, then the paused frame
        // where the sound is.
        var after = Replay()
        after.steady(0, 10, 50_000)
        after.sent(.pause, at: 10)
        after.paused(10.2, 60_000)
        after.sent(.play, at: 18)
        after.read(18.2, 63_200)
        after.sent(.pause, at: 19)
        after.paused(19.2, 61_000)
        after.sent(.play, at: 25)
        after.read(25.2, 64_200)
        after.steady(30.2, 45, 66_200, step: 5)
        #expect(after.flushes == [])
    }

    @Test func aRebufferAfterAPlayStandsStill() {
        // Six seconds of buffering or connecting at the paused position, read
        // at its start and its end, and read each second.
        for state in [AndroidPlayback.buffering, AndroidPlayback.connecting] {
            var ends = Replay()
            ends.steady(0, 10, 50_000)
            ends.sent(.pause, at: 10)
            ends.paused(10.2, 60_000)
            ends.sent(.play, at: 18)
            ends.read(18.2, 60_000, state: state)
            ends.read(24.2, 60_000)
            ends.steady(25.2, 40, 61_000)
            #expect(ends.flushes == [], "state \(state), read at its start and end")
            var each = Replay()
            each.steady(0, 10, 50_000)
            each.sent(.pause, at: 10)
            each.paused(10.2, 60_000)
            each.sent(.play, at: 18)
            for k in 0..<6 { each.read(18.2 + Double(k), 60_000, state: state) }
            each.steady(24.2, 40, 60_000)
            #expect(each.flushes == [], "state \(state), read each second")
        }
    }

    @Test func aRateOtherThanOneAfterAHoldIsNoSeek() {
        for rate in [0.5, 2.0] {
            var r = Replay()
            r.steady(0, 10, 50_000, step: 5)
            r.sent(.pause, at: 10)
            r.paused(10.2, 60_000)
            r.sent(.play, at: 18)
            r.read(18.2, 63_100, speed: rate)
            r.steady(23.2, 60, 60_000 + Int64(5_000 * rate), step: 5, speed: rate)
            #expect(r.flushes == [], "\(rate)x")
        }
    }

    @Test func aShortCueOnRepeatOneIsNoSeek() {
        for cue: Int64 in [4_000, 5_000] {
            var r = Replay()
            for k in 0..<30 {
                for j in 0..<Int(cue / 1_000) {
                    r.read(Double(k) * Double(cue) / 1_000 + Double(j), Int64(j) * 1_000, duration: cue)
                }
            }
            #expect(r.flushes == [], "a cue of \(cue) ms")
        }
    }

    @Test func anABLoopThatReturnsPastTheSlackFlushesAtEveryLoopAsBefore() {
        // A 5 s cue that loops to 2 s: the cost the widened bound does not
        // change, up to the depth of correct sound lost per loop.
        var r = Replay()
        r.read(0, 2_000, duration: 5_000)
        for k in 1...120 { r.read(5.0 * Double(k), 2_000, duration: 5_000) }
        #expect(r.flushes == (1...120).map { 5.0 * Double($0) })
    }

    @Test func aSeekIsASeekWhateverTheSpacingOfTheReadings() {
        for step in [0.5, 1, 2, 5, 10] {
            var r = Replay()
            r.steady(0, 60, 10_000, step: step)
            r.read(60 + step, 10_000 + 60_000 + Int64(step * 1_000) + 2_500)
            r.steady(60 + 2 * step, 90, 10_000 + 60_000 + Int64(2 * step * 1_000) + 2_500, step: step)
            #expect(r.flushes == [60 + step], "readings \(step) s apart")
        }
    }

    @Test func aCachedRereadBetweenFreshReadingsChangesNothing() {
        var r = Replay()
        for k in 0..<12 {
            r.read(10.0 * Double(k), 10_000 + 10_000 * Int64(k))
            r.reread(10.0 * Double(k) + 5)
        }
        #expect(r.flushes == [])
    }

    // The bounds

    @Test func theBoundsAreTheDepthAndTheSlackFromAPlayAndFromAFlush() {
        // The head reading may lead the paused one by up to 4.5 s.
        for (head, flushes) in [(Int64(4_200), [Double]()), (4_400, [18.2])] {
            var r = Replay()
            r.steady(0, 10, 50_000)
            hold(&r, pause: 10, position: 60_000, play: 18, head: head, after: 0)
            #expect(r.flushes == flushes, "a head \(head + 200) ms ahead")
        }
        // The reading after the head may be behind by up to 4.5 s.
        for (back, flushes) in [(Int64(4_400), [Double]()), (4_600, [23.2])] {
            var r = Replay()
            r.steady(0, 10, 50_000)
            hold(&r, pause: 10, position: 60_000, play: 18, after: 0)
            r.read(23.2, 63_200 + 5_000 - back)
            #expect(r.flushes == flushes, "\(back) ms behind the head")
        }
        // And, after a flush a reading decided, either way.
        for off: Int64 in [4_400, -4_400, 4_600, -4_600] {
            var r = Replay()
            r.steady(0, 10, 50_000)
            r.read(10, 90_000)
            r.read(15, 95_000 + off)
            #expect(r.flushes == (abs(off) > 4_500 ? [10, 15] : [10]), "\(off) ms off after a flush")
        }
    }

    @Test func aRewindIsASeekFromThePlayOnEvenInsideTheWidenedBound() {
        // Behind the paused reading by 2 s at the head: the bound behind is
        // the slack, ahead it is the depth and the slack.
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.sent(.play, at: 18)
        r.read(18.2, 58_000)
        #expect(r.flushes == [18.2])
    }

    @Test func theWidenedBoundEndsTwiceTheDepthAndTheMarginAfterThePlay() {
        // The Play at 18; the bound is wide for a reading whose predecessor
        // was first seen by 28.
        var inside = Replay()
        inside.steady(0, 10, 50_000)
        hold(&inside, pause: 10, position: 60_000, play: 18, after: 0)
        inside.read(27.5, 72_500)
        inside.read(28.5, 76_500)  // 3 s ahead of 73.5 s
        #expect(inside.flushes == [])
        var outside = Replay()
        outside.steady(0, 10, 50_000)
        hold(&outside, pause: 10, position: 60_000, play: 18, after: 0)
        outside.read(28.5, 73_500)
        outside.read(29.5, 77_500)  // 3 s ahead of 74.5 s
        #expect(outside.flushes == [29.5])
    }

    @Test func aSeekLongAfterAFlushOrAPlayIsStillASeek() {
        var flushed = Replay()
        flushed.steady(0, 10, 50_000)
        flushed.read(10, 90_000)
        flushed.steady(11, 60, 91_000)
        flushed.read(60, 142_500)  // 2.5 s ahead of 140 s
        #expect(flushed.flushes == [10, 60])
        var played = Replay()
        played.steady(0, 10, 50_000)
        hold(&played, pause: 10, position: 60_000, play: 18, after: 0)
        played.steady(19.2, 60, 61_200)
        played.read(60.2, 104_700)  // 2.5 s ahead of 102.2 s
        #expect(played.flushes == [60.2])
    }

    // What flushes at once, and what forgets the Play and the flush (M4)

    /// A flush a reading decided, and a reading 3 s ahead of where the next
    /// one goes: the ordinary slack says seek, the widened bound does not.
    private func afterAFlush(duration: Int64 = 0) -> Replay {
        var r = Replay()
        r.steady(0, 10, 50_000, duration: duration)
        r.read(10, 90_000, duration: duration)
        return r
    }

    @Test func aSkipOrSeekTheHostSendsFlushesAtOnceAndForgets() {
        for op: AndroidMediaOp in [.next, .previous, .fastForward, .rewind, .seek(positionMs: 120_000)] {
            var flushed = afterAFlush()
            flushed.sent(op, at: 12)
            flushed.read(13, 96_000)
            #expect(flushed.flushes == [10, 12, 13], "\(op) after a flush")
            var played = Replay()
            played.steady(0, 10, 50_000)
            hold(&played, pause: 10, position: 60_000, play: 18, after: 0)
            played.sent(op, at: 20)
            played.read(21, 69_000)
            #expect(played.flushes == [20, 21], "\(op) after a Play")
        }
    }

    @Test func aTrackChangeInTheMiddleOfATrackFlushesAtOnceAndForgets() {
        var r = afterAFlush(duration: 200_000)
        r.read(12, 30_000, title: "B", duration: 200_000)
        r.read(13, 34_000, title: "B", duration: 200_000)
        #expect(r.flushes == [10, 12, 13])
    }

    @Test func anotherApplicationsSessionFlushesAtOnceAndForgets() {
        var r = afterAFlush()
        r.read(12, 10_000, package: "com.example.other")
        r.read(13, 14_000, package: "com.example.other")
        #expect(r.flushes == [10, 12, 13])
    }

    @Test func aSessionThatIsGoneForgets() {
        var r = afterAFlush()
        r.gone(at: 12, keeping: true)
        r.read(13, 96_000)
        #expect(r.flushes == [10, 12, 13])
    }

    @Test func aDiscardForgetsHeldOrNot() {
        var unheld = afterAFlush()
        unheld.discard(at: 12)
        unheld.read(13, 96_000)
        #expect(unheld.flushes == [10, 13])
        var held = afterAFlush()
        held.sent(.pause, at: 11)
        held.paused(11.2, 91_000)
        held.discard(at: 12)
        held.read(13, 94_000)
        #expect(held.flushes == [10, 12, 13])
    }

    @Test func aStopThatPlaysOutForgets() {
        var r = afterAFlush()
        r.sent(.stop, at: 12)
        r.read(13, 96_000)
        #expect(r.flushes == [10, 13])
    }

    @Test func theEndOfTheRunForgets() {
        var r = afterAFlush()
        r.runEnded(at: 12)
        r.read(13, 96_000)
        #expect(r.flushes == [10, 13])
    }

    // The shapes of the image before it (a paused reading that creeps, a head that stays) and the rows of the earlier design

    /// The paused session creeps toward the paused head while the output
    /// holds, the Play reads that head (3 s ahead of the sound), and the
    /// readings after it stay there until the sound is heard.
    @Test func aPausedSessionThatCreepsToItsHeadAndReadsItAtThePlayIsNoSeek() {
        var r = Replay()
        r.steady(0, 30, 27_000)
        r.sent(.pause, at: 30)
        r.paused(30.3, 57_000)
        for k in 1..<8 { r.paused(30.3 + Double(k), 57_000 + 200 * Int64(k)) }
        r.sent(.play, at: 38)
        r.read(38.2, 60_000)
        for k in 0..<3 { r.read(39.2 + Double(k), 60_000) }
        r.steady(42.2, 60, 61_200)
        #expect(r.flushes == [])
    }

    @Test func aTrackThatAdvancesRightAfterAPlayIsNoSeekWhenItsLengthComesLate() {
        // Pause at 118 s of 120, the Play, the advance to the next track two
        // seconds on, and that track's length one reading later.
        var r = Replay()
        r.steady(0, 10, 108_000, duration: 120_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 118_200, duration: 120_000)
        r.sent(.play, at: 15)
        r.read(15.2, 118_200, duration: 120_000)
        r.read(17.2, 0, title: "B")
        r.read(18.2, 1_000, title: "B", duration: 200_000)
        r.steady(19.2, 40, 2_000, title: "B", duration: 200_000)
        #expect(r.flushes == [])
    }

    @Test func aTrackThatRepeatsRightAfterAPlayIsNoSeek() {
        var r = Replay()
        r.steady(0, 10, 108_000, duration: 120_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 118_200, duration: 120_000)
        r.sent(.play, at: 15)
        r.read(15.2, 118_200, duration: 120_000)
        r.read(17.2, 0, duration: 120_000)
        r.steady(18.2, 40, 1_000, duration: 120_000)
        #expect(r.flushes == [])
    }

    @Test func aStopThenAFreshPlayRightAfterAPlayIsNoSeek() {
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_200)
        r.sent(.play, at: 15)
        r.read(15.2, 60_200)
        r.read(16.2, 61_200)
        r.read(17, 0, state: AndroidPlayback.stopped)
        r.read(18, 0)
        r.steady(19, 40, 1_000)
        #expect(r.flushes == [])
    }

    @Test func aPauseAndAPlayHalfASecondApartAreNoSeek() {
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.sent(.play, at: 15)
        r.steady(15.2, 21.2, 60_000)
        r.sent(.pause, at: 21.3)
        r.sent(.play, at: 21.8)
        r.steady(22.2, 40, 67_000)
        #expect(r.flushes == [])
    }

    @Test func aSecondHoldWhoseGuestReportsItsHeadAheadIsNoSeek() {
        // The second paused reading is 3 s ahead of the sound, and the next
        // one after the Play is where the sound is.
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.sent(.play, at: 15)
        r.steady(15.2, 21.2, 60_000)
        r.sent(.pause, at: 21.3)
        r.paused(21.5, 69_000)
        r.sent(.play, at: 22.3)
        r.read(22.5, 69_000)
        r.steady(25.5, 45, 69_200)
        #expect(r.flushes == [])
    }

    @Test func aRateChangeAfterTheResumeIsNoSeek() {
        // Four seconds at 1x, then 2x.
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.sent(.play, at: 15)
        r.steady(15.2, 19.2, 60_000)
        r.read(19.2, 64_000, speed: 2)
        r.steady(20.2, 30, 66_000, speed: 2)
        #expect(r.flushes == [])
    }

    @Test func aBufferingAfterTheResumeIsNoSeek() {
        // Six seconds of buffering at the paused position, then it plays.
        var r = Replay()
        r.steady(0, 10, 50_000)
        r.sent(.pause, at: 10)
        r.paused(10.2, 60_000)
        r.sent(.play, at: 15)
        for k in 0..<6 { r.read(15.2 + Double(k), 60_000, state: AndroidPlayback.buffering) }
        r.steady(21.2, 40, 60_000)
        #expect(r.flushes == [])
    }

    @Test func aSeekTheHostSentAfterAPlayFlushesAndItsConfirmationToo() {
        var r = Replay()
        hold(&r, pause: 10, position: 60_200, play: 18, head: 0, after: 0)
        r.sent(.seek(positionMs: 120_000), at: 20)
        r.read(21, 120_000)
        r.steady(22, 40, 121_000)
        #expect(r.flushes == [20, 21])
    }

    @Test func aUnheldDiscardThenAGuestSeekFlushesTwice() {
        // A flush a reading decided, the mode that passes no media through,
        // and a guest seek.
        var r = Replay()
        r.steady(0, 1, 10_000)
        r.read(1, 40_000)
        r.read(2, 41_000)
        r.discard(at: 3)
        r.steady(4, 7, 43_000)
        r.read(7, 90_000)
        r.steady(8, 12, 91_000)
        #expect(r.flushes == [1, 7])
    }

    @Test func aSkipTheHostSendsAndItsConfirmationInsideTheJumpOfAFlushFlushThreeTimes() {
        var r = Replay()
        r.steady(0, 1, 10_000)
        r.read(1, 40_000, duration: 200_000)
        r.steady(2, 4, 41_000, duration: 200_000)
        r.sent(.next, at: 4)
        r.read(5, 30_000, title: "B", duration: 200_000)
        r.steady(6, 10, 31_000, title: "B", duration: 200_000)
        #expect(r.flushes == [1, 4, 5])
    }

    @Test func aTrackChangeInTheMiddleFlushesButANaturalOneDoesNot() {
        // The person skipped in the guest's own controls.
        var skipped = CushionPlan()
        let first = track("One", position: 100_000)
        let next = track("Two", position: 0, updated: 105_000, duration: 200_000)
        #expect(read(&skipped, first, next) == [.flush])
        // The track ended and the next began: its last seconds are heard.
        var natural = CushionPlan()
        let ending = track("Two", position: 198_000, updated: 100_000, duration: 200_000)
        let following = track("Three", position: 0, updated: 102_500, duration: 180_000)
        #expect(read(&natural, ending, following) == [])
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

    @Test func switchingTheMediaOffForgetsTheFlushOfSoundThatIsNotHeld() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        let sought = session(position: 150_000, updated: 102_000)
        #expect(cushions(machine.handle(.mediaSession(sought, uptimeMs: 102_000, guestRun: run), env: env, at: 2.2)) == [.flush])
        // The mode that passes no media through, and back: nothing is held,
        // and a reading 3 s ahead of where the last one went is a seek again.
        env.mode = .pause
        #expect(cushions(machine.handle(.modeChanged, env: env, at: 3)).isEmpty)
        env.mode = .media
        _ = machine.handle(.modeChanged, env: env, at: 4)
        let ahead = session(position: 156_000, updated: 105_000)
        #expect(cushions(machine.handle(.mediaSession(ahead, uptimeMs: 105_000, guestRun: run), env: env, at: 5)) == [.flush])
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
