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

    // MARK: What the person asks

    @Test func aPauseHoldsAtOnceAndAPlayResumes() {
        var plan = CushionPlan()
        #expect(plan.person(.pause, togglePlays: false, at: 1) == [.hold])
        #expect(plan.held && plan.awaitingGuest)
        #expect(plan.person(.pause, togglePlays: false, at: 2) == [], "a second Pause holds nothing more")
        #expect(plan.person(.play, togglePlays: true, at: 3) == [.resume])
        #expect(!plan.held && !plan.awaitingGuest)
        #expect(plan.person(.play, togglePlays: true, at: 4) == [], "a Play of what is not held says nothing")
    }

    @Test func aToggleHoldsWhatPlaysAndResumesWhatIsHeld() {
        var plan = CushionPlan()
        #expect(plan.person(.togglePlayPause, togglePlays: false, at: 1) == [.hold])
        #expect(plan.person(.togglePlayPause, togglePlays: true, at: 2) == [.resume])
    }

    @Test func aSkipAndASeekFlushAndTouchNoHold() {
        for command: RemoteCommand in [
            .nextTrack, .previousTrack, .skipForward(seconds: 15), .skipBackward(seconds: 15),
            .changePlaybackPosition(seconds: 90),
        ] {
            var plan = CushionPlan()
            #expect(plan.person(command, togglePlays: false, at: 1) == [.flush])
            #expect(!plan.held)
        }
        // A seek of a held cushion keeps the hold: the Play resumes the new sound.
        var plan = CushionPlan()
        _ = plan.person(.pause, togglePlays: false, at: 1)
        #expect(plan.person(.nextTrack, togglePlays: false, at: 2) == [.flush])
        #expect(plan.held)
    }

    @Test func aStopFlushesAndEndsTheHold() {
        var plan = CushionPlan()
        #expect(plan.person(.stop, togglePlays: false, at: 1) == [.flush])
        _ = plan.person(.pause, togglePlays: false, at: 2)
        #expect(plan.person(.stop, togglePlays: false, at: 3) == [.flush, .resume])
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

    @Test func aPauseNearTheEndOfATrackPlaysTheSoundOut() {
        var plan = CushionPlan()
        // 2 s from the end, inside the depth and the margin.
        let playing = track(position: 238_000)
        let paused = track(state: AndroidPlayback.paused, position: 239_500, updated: 101_500)
        #expect(read(&plan, playing, paused) == [])
        #expect(!plan.held)
        // And so does a stop.
        let stopped = track(state: AndroidPlayback.stopped, position: 70_000, updated: 110_000)
        #expect(read(&plan, track(), stopped) == [])
    }

    @Test func aPauseWhereThePositionOrTheLengthIsNotKnownHoldsNothing() {
        var plan = CushionPlan()
        let playing = musicSession(state: AndroidPlayback.playing, positionMs: 5_000, updatedMs: 100_000)
        let paused = musicSession(state: AndroidPlayback.paused, positionMs: 6_000, updatedMs: 101_000)
        #expect(read(&plan, playing, paused) == [], "a session with no length cannot tell the middle from the end")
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

    @Test func aSeekWhilePausedFlushesAndKeepsTheHold() {
        var plan = CushionPlan()
        let paused = track(state: AndroidPlayback.paused, position: 70_000, updated: 110_000)
        _ = read(&plan, track(), paused)
        let moved = track(state: AndroidPlayback.paused, position: 20_000, updated: 115_000)
        #expect(read(&plan, paused, moved) == [.flush])
        #expect(plan.held)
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
        _ = plan.person(.pause, togglePlays: false, at: 1)
        let other = track(package: "com.example.other")
        #expect(read(&plan, track(), other) == [.flush, .resume])
        #expect(!plan.held)
    }

    @Test func theFirstSessionReadFlushesNothing() {
        var plan = CushionPlan()
        #expect(read(&plan, nil, track()) == [])
    }

    @Test func aSessionThatEndsWhileHeldDropsTheSoundAndOneThatPlaysEndsPlaysOut() {
        var held = CushionPlan()
        _ = held.person(.pause, togglePlays: false, at: 1)
        #expect(read(&held, track(), nil) == [.flush, .resume])
        var playing = CushionPlan()
        #expect(read(&playing, track(), nil) == [], "the end of a track is played out")
    }

    // MARK: A Pause the guest does not answer

    @Test func aReadingThatStillPlaysRightAfterThePauseIsFromBeforeIt() {
        var plan = CushionPlan()
        _ = plan.person(.pause, togglePlays: false, at: 1)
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
        _ = plan.person(.pause, togglePlays: false, at: 10)
        let playing = track()
        #expect(plan.recheck(playing, at: 11) == [], "not yet")
        #expect(plan.held)
        #expect(plan.recheck(playing, at: 10 + CushionPlan.pauseAnswerBound) == [.resume])
        #expect(!plan.held)
        // A guest that did answer by then leaves the hold alone.
        var answered = CushionPlan()
        _ = answered.person(.pause, togglePlays: false, at: 10)
        let paused = track(state: AndroidPlayback.paused)
        _ = read(&answered, playing, paused, at: 10.5)
        #expect(answered.recheck(paused, at: 20) == [])
        #expect(answered.held)
    }

    // MARK: The run

    @Test func theEndOfTheRunEndsTheHold() {
        var plan = CushionPlan()
        #expect(plan.runEnded() == [])
        _ = plan.person(.pause, togglePlays: false, at: 1)
        #expect(plan.runEnded() == [.resume])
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

    @Test func aSeekFromTheLockScreenAndOneTheSessionReportsFlushTwice() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        #expect(cushions(machine.handle(.remote(.changePlaybackPosition(seconds: 150)), env: env, at: 2)) == [.flush])
        let sought = session(position: 150_000, updated: 102_000)
        #expect(cushions(machine.handle(.mediaSession(sought, uptimeMs: 102_000, guestRun: run), env: env, at: 2.2)) == [.flush])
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

    @Test func theEndOfTheRunResumesAHeldOutput() {
        var (machine, env) = machine(depth: 3_000)
        let run = machine.runGeneration
        _ = machine.handle(.mediaSession(session(), uptimeMs: 100_000, guestRun: run), env: env, at: 1)
        _ = machine.handle(.remote(.pause), env: env, at: 2)
        #expect(cushions(machine.handle(.guestDidEnd, env: env, at: 3)) == [.resume])
        #expect(!machine.cushion.held)
    }
}
