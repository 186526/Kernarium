// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Every sequence that the reviews of the rebuilt core replayed, as a named
// test. Each runs through the same harness as the bounded search, so every
// invariant and oracle holds after each step, and then states what the
// sequence is about. The words follow the reviews: BG and FG are the edges,
// A and B the selected sessions, "end(yes)" an interruption that may resume.

struct MediaReviewReplayTests {
    private func replay(_ events: [Ev]) -> Sim {
        var sim = Sim.started()
        for event in events {
            let applied = sim.apply(event)
            #expect(applied, "\(event) was not applicable")
        }
        #expect(sim.violations.isEmpty, "\(sim.violations)")
        return sim
    }

    private func count(_ sim: Sim, _ op: AndroidMediaOp, to package: String? = nil) -> Int {
        sim.dispatched.filter { $0.0 == op && (package == nil || $0.1 == package) }.count
    }

    private func ended(_ sim: Sim, _ package: String = Frames.a) -> Int {
        count(sim, .pause, to: package) + count(sim, .stop, to: package)
    }

    private var pausedBehindTheEdge: (Sim) -> Bool {
        { sim in
            if case .backgroundPaused = sim.machine.run { return true }
            return false
        }
    }

    // MARK: Codex

    @Test func codexI1AGuestThatStartsAfterTerminateDoesNotTakeTheHoldTwice() {
        let sim = replay([.enterBackground, .terminate, .start, .enterBackground])
        #expect(sim.world.gpuHeld == sim.machine.gpuHeld)
    }

    @Test func codexI4AJustCancelledWakeKeepsItsTargetAndPausesNoOtherSession() {
        // The person paused A during the wake; B plays when the resume returns.
        let sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdPlay, .cmdPause, .bPlay, .resumeReturns])
        #expect(count(sim, .pause, to: Frames.b) == 0 && count(sim, .stop, to: Frames.b) == 0)
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func codexI4TheCommandsOfAWokenGuestGoOutWhenTheGuestCanBeAsked() {
        var sim = Sim.started()
        for event in [Ev.aPlay, .started, .aPause, .enterBackground, .cmdPlay] {
            let applied = sim.apply(event)
            #expect(applied)
        }
        // While it resumes nothing can be asked; once it is back the commands
        // go out, and the public predicate says the guest can be asked.
        #expect(!sim.machine.guestCanBeAsked)
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(count(sim, .play, to: Frames.a) == 1)
        #expect(sim.machine.guestCanBeAsked)
        #expect(sim.violations.isEmpty, "\(sim.violations)")
    }

    @Test func codexI5AndI6APauseCancelsTheRecoveryThatAnEdgeWouldReconstruct() {
        let sim = replay([.enterBackground, .enterForeground, .aBuffer, .intBegan, .cmdPause, .enterBackground,
                          .enterForeground, .intEndedYes, .resumeReturns])
        #expect(count(sim, .play) == 0)
    }

    @Test func codexI7ARouteLostDuringAResumeIsPausedWhateverTheEdgesInBetween() {
        let sim = replay([.enterBackground, .enterForeground, .aBuffer, .routeLost, .enterBackground, .enterForeground,
                          .resumeReturns])
        #expect(ended(sim) >= 1)
    }

    @Test func codexI7ARouteLostIsNotReplayedByTheInterruptionThatFollows() {
        let sim = replay([.aPlay, .routeLost, .intBegan, .aPause, .intEndedYes])
        #expect(count(sim, .play) == 0)
    }

    @Test func codexI8AnInterruptionBehindTheEdgeKeepsTheProcessScheduledUntilTheQuiesceIsIssued() {
        var sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdPlay, .intBegan])
        #expect(!sim.world.assertions.isEmpty)
        #expect(sim.machine.resumesInFlight == 1)
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(sim.world.assertions.isEmpty)
        #expect(sim.machine.resumesInFlight == 0)
        if case .backgroundPaused(_, 0, nil) = sim.machine.run {} else { Issue.record("not quiesced: \(sim.machine.run)") }
        #expect(sim.violations.isEmpty, "\(sim.violations)")
    }

    @Test func codexI9ReleasingASilentStreamIsNoFreshEvidence() {
        let sim = replay([.silence, .aBuffer, .started, .wait700, .released, .routeLost])
        #expect(count(sim, .pause) == 0)
        let stopped = replay([.aBuffer, .started, .silence, .wait700, .stopped, .routeLost])
        #expect(count(stopped, .pause) == 0)
        let interrupted = replay([.aBuffer, .started, .silence, .wait700, .stopped, .intBegan])
        #expect(count(interrupted, .pause) == 0)
    }

    @Test func codexI9AnInterruptionThatEndedBehindTheEdgeLongAgoPlaysNothingAtTheReturn() {
        var sim = replay([.aPlay, .started, .enterBackground, .intBegan, .wait700, .intEndedYes, .enterForeground])
        // The settle is not made into a recovery that waits for the resume.
        if case .awaitingForegroundResume = sim.machine.interruption { Issue.record("an expired card was turned into a recovery") }
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(count(sim, .play) == 0)
        let neverSounded = replay([.aPlay, .intBegan, .enterBackground, .intEndedYes, .enterForeground, .resumeReturns])
        #expect(count(neverSounded, .play) == 0)
    }

    @Test func codexI10AGraceThatEndsAlwaysDeliversItsQuiesce() {
        var sim = replay([.enterBackground, .enterForeground, .aPlay, .started, .enterBackground, .restart, .wait15])
        // The resume that is outstanding keeps the quiesce owed, and an
        // assertion keeps the process scheduled until it is issued.
        #expect(!sim.world.assertions.isEmpty)
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(sim.world.assertions.isEmpty)
        if case .backgroundPaused(_, 0, nil) = sim.machine.run {} else { Issue.record("not quiesced: \(sim.machine.run)") }
        #expect(sim.violations.isEmpty, "\(sim.violations)")
    }

    @Test func codexI14SelectingAnotherSessionEndsTheCardOfTheFirst() {
        let sim = replay([.aPlay, .started, .bPause, .aPause, .enterBackground, .cmdPlay])
        if case .backgroundWaking = sim.machine.run { Issue.record("a guest was woken for a card that was gone") }
        #expect(!sim.machine.media.cardIsKept(at: sim.now))
    }

    @Test func codexR5AWaitingPlayForASessionIsDroppedWhenAnotherIsSelected() {
        let sim = replay([.aPlay, .started, .enterBackground, .intBegan, .intEndedYes, .wait06, .bPause, .aPause,
                          .resumeReturns])
        #expect(count(sim, .play) == 0)
        // Nothing is left to wake the guest for: it is paused when it is back,
        // and does not wait for output that was never asked for.
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func codexD1ASecondInterruptionDoesNotReplayWhatThePersonPausedInTheFirst() {
        let sim = replay([.enterBackground, .enterForeground, .aBuffer, .intBegan, .cmdPause, .intEndedNo, .intBegan,
                          .aPause, .enterBackground, .enterForeground, .intEndedYes, .resumeReturns])
        #expect(count(sim, .play) == 0)
    }

    @Test func codexD2AnInterruptionThatPausedNothingAuthorisesNoPlayAfterTheEdges() {
        let sim = replay([.enterBackground, .enterForeground, .aBuffer, .intBegan, .enterBackground, .enterForeground,
                          .intEndedYes, .resumeReturns])
        #expect(count(sim, .play) == 0)
    }

    @Test func codexD3ARouteLostDuringAResumeIsNotForgottenAtTheNextForeground() {
        let sim = replay([.enterBackground, .enterForeground, .aBuffer, .routeLost, .enterBackground, .enterForeground,
                          .resumeReturns])
        #expect(ended(sim) >= 1)
        // And a loss owed in front, with the edge after it, never keeps the guest.
        let kept = replay([.enterBackground, .enterForeground, .aBuffer, .routeLost, .enterBackground])
        if case .backgroundMedia = kept.machine.run { Issue.record("kept with a Pause owed") }
    }

    @Test func codexD4AQueuedSeekDoesNotClearAPauseOwed() {
        let sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdPlay, .aSeek, .started, .cmdPause, .cmdSkip,
                          .resumeReturns])
        #expect(pausedBehindTheEdge(sim))
        #expect(ended(sim) >= 1)
    }

    @Test func codexD4AFullQueueDoesNotLoseAPause() {
        var sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdNext, .cmdNext, .cmdNext, .cmdNext, .cmdPause,
                          .resumeReturns])
        #expect(ended(sim) >= 1)
        // Nothing played, so the wake times out and the guest is paused.
        let applied = sim.apply(.wait15)
        #expect(applied)
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func codexD7ALateNextDoesNotClearTheQuiesceARouteLossOwes() {
        let sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdPlay, .aNoActions, .started, .routeLost,
                          .cmdNext, .resumeReturns])
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func codexD7ARejectedNextLeavesTheSameObligation() {
        let sim = replay([.aPlay, .started, .aPause, .enterBackground, .cmdPlay, .aNoActions, .started, .routeLost,
                          .cmdSkip, .cmdNext, .resumeReturns])
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func codexAWaitThatIsNewCarriesItsOwnAge() {
        // PLAYING, 8 s, then BUFFERING: at 27 s the wait is 19 s old.
        let sim = replay([.aPlay, .wait4, .wait4, .aBuffer, .wait15, .wait4, .routeLost])
        #expect(ended(sim) == 1)
    }

    // MARK: Opus

    @Test func opusMust1ARouteLossInFrontOfASessionThatOffersNothingRefusesTheNextKeep() {
        let sim = replay([.aNoActions, .started, .routeLost, .enterBackground])
        #expect(pausedBehindTheEdge(sim))
        var later = sim
        let applied = later.apply(.wait15)
        #expect(applied)
        #expect(pausedBehindTheEdge(later))
        #expect(later.violations.isEmpty, "\(later.violations)")
    }

    @Test func opusARouteLossLongBeforeTheEdgeIsForgottenAndTheMediaKept() {
        let sim = replay([.aNoActions, .started, .routeLost, .wait15, .enterBackground])
        if case .backgroundMedia = sim.machine.run {} else { Issue.record("the loss outlived its bound: \(sim.machine.run)") }
    }

    @Test func opusShouldAAnInterruptionsSettleThatNeverFiredPlaysNothingAtTheReturn() {
        let sim = replay([.aPlay, .started, .enterBackground, .intBegan, .intEndedYes, .suspend15, .enterForeground,
                          .resumeReturns])
        #expect(count(sim, .play) == 0)
    }

    @Test func opusShouldAAnInterruptionsSettleThatFiresLateWakesNothing() {
        let sim = replay([.aPlay, .started, .enterBackground, .intBegan, .intEndedYes, .suspend15, .fireDue])
        #expect(count(sim, .play) == 0)
        if case .backgroundWaking = sim.machine.run { Issue.record("woken late") }
    }

    @Test func opusShouldAAnInterruptionThatEndsAtOnceStillPlaysBehindTheEdge() {
        // The guard against a late Play does not take the prompt one.
        var sim = replay([.aPlay, .started, .enterBackground, .intBegan, .intEndedYes])
        let applied = sim.apply(.wait06)
        #expect(applied)
        if case .backgroundWaking = sim.machine.run {} else { Issue.record("not woken: \(sim.machine.run)") }
    }

    // MARK: What an obligation is

    @Test func aPausePressedWhileTheGuestResumesInFrontIsDeliveredWhenItReturns() {
        let sim = replay([.aPlay, .enterBackground, .enterForeground, .cmdPause, .resumeReturns])
        #expect(ended(sim) == 1)
    }

    @Test func aPausePressedWhileTheGuestResumesInFrontSurvivesTheNextEdge() {
        let sim = replay([.aPlay, .enterBackground, .enterForeground, .started, .cmdPause, .enterBackground])
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func aStopOnlySessionIsNotStoppedByAnInterruptionThatOwesOnlyAPause() {
        let sim = replay([.enterBackground, .enterForeground, .aStopOnly, .intBegan, .resumeReturns])
        #expect(count(sim, .stop) == 0)
    }

    @Test func aGuestThatStartsAfterTerminateEndsTheSpacePauseOfTheOldRun() {
        let sim = replay([.beginSpace, .terminate, .start])
        #expect(!sim.world.spacePauser)
    }

    // MARK: Found by the search while the machine was rebuilt

    @Test func foundARouteLossNothingCouldEndIsNotClearedByAPauseThatOffersNothing() {
        let sim = replay([.aNoActions, .started, .routeLost, .cmdPause, .enterBackground])
        #expect(pausedBehindTheEdge(sim))
    }

    @Test func foundARouteLossNothingCouldEndIsEndedWhenTheSessionOffersAWay() {
        let sim = replay([.aNoActions, .routeLost, .aPlay])
        #expect(ended(sim) == 1)
    }

    @Test func foundAToggleThatWakesTheGuestIsAPlayWhateverPlaysWhenItGoesOut() {
        let sim = replay([.aPlay, .started, .released, .enterBackground, .cmdToggle, .started, .resumeReturns])
        #expect(count(sim, .pause) == 0)
    }

    @Test func foundAToggleOfWhatPlaysThatOffersNoPauseStillCancelsTheRecovery() {
        let sim = replay([.aPlay, .started, .intBegan, .aStopOnly, .cmdToggle, .aPlay, .intEndedYes])
        #expect(count(sim, .play) == 0)
    }

    @Test func foundAFrameThatSaysPausedEndsWhatAnInterruptionOwedAndItsRecovery() {
        let sim = replay([.enterBackground, .enterForeground, .aPlay, .intBegan, .aPause, .resumeReturns, .intEndedYes])
        #expect(count(sim, .play) == 0)
    }

    @Test func foundAnEndThatAdvisesToResumePaysNothingOwedEvenAfterTheOutputStartedAgain() {
        let sim = replay([.enterBackground, .enterForeground, .aPlay, .intBegan, .started, .intEndedYes, .resumeReturns])
        #expect(ended(sim) == 0)
        #expect(count(sim, .play) == 0)
    }

    @Test func foundThePersonsPauseAfterARouteLossStillEndsWhatOnlyAStopCanEnd() {
        let sim = replay([.enterBackground, .enterForeground, .aPlay, .routeLost, .cmdPause, .aStopOnly, .resumeReturns])
        #expect(count(sim, .stop, to: Frames.a) == 1)
    }

    @Test func foundWhatIsOwedSurvivesTheSettingBeingSwitchedAndBack() {
        let sim = replay([.enterBackground, .enterForeground, .bPause, .cmdPause, .modePause, .modeMedia, .resumeReturns])
        #expect(ended(sim, Frames.b) == 1)
    }

    @Test func foundARecoveryWhoseCardExpiresWhileTheResumeRunsPlaysNothing() {
        // The card is kept when the guest returns and gone a few seconds later,
        // inside the age the recovery may have: the resume's completion looks
        // at the card again.
        var sim = replay([.aPlay, .started, .enterBackground, .intBegan])
        sim.now += 597
        for event in [Ev.intEndedYes, .enterForeground] {
            let applied = sim.apply(event)
            #expect(applied)
        }
        sim.now += 4
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(count(sim, .play) == 0)
        #expect(sim.violations.isEmpty, "\(sim.violations)")
    }

    // MARK: Found by the long random walks

    @Test func soakAPauseAskedTwiceWhileTheGuestWakesGoesOutOnce() {
        let sim = replay([.started, .aTitle, .aPause, .enterBackground, .cmdNext, .cmdPause, .cmdPause, .resumeReturns])
        #expect(count(sim, .pause, to: Frames.a) <= 1)
    }

    @Test func soakAStopQueuedForASessionThatAndroidThenPausedIsNotSent() {
        let sim = replay([.bPlay, .started, .bPause, .enterBackground, .cmdNext, .cmdStop, .bPause, .resumeReturns])
        #expect(count(sim, .stop, to: Frames.b) == 0)
    }

    @Test func soakAPlayAskedAfterAStopWhileTheGuestWakesLeavesNoStop() {
        let sim = replay([.aTitle, .started, .beginSpace, .enterBackground, .spaceRunning, .cmdNext, .cmdStop, .cmdPlay,
                          .resumeReturns])
        #expect(count(sim, .stop, to: Frames.a) == 0)
    }

    @Test func soakTheLastSoundThatStoppedStaysEvidenceAfterASilentStreamIsReleased() {
        let sim = replay([.aBuffer, .suspend700, .started, .released, .started, .silence, .released, .intBegan])
        #expect(count(sim, .pause, to: Frames.a) == 1)
    }

    @Test func soakAPauseQueuedForAWokenGuestIsStillOwedWhenThePersonReturns() {
        var sim = replay([.started, .bPlay, .silence, .enterBackground, .cmdNext, .started, .sound, .cmdToggle,
                          .enterForeground])
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(ended(sim, Frames.b) == 1)
    }

    @Test func soakAQuiesceThatIsOnlyOwedCarriesTheRouteLossThatNothingCouldEnd() {
        // The edge's quiesce waits for a resume, the person returns first, and
        // the next edge must still not keep the guest for the lost route.
        let sim = replay([.enterBackground, .aNoActions, .enterForeground, .started, .routeLost, .enterBackground,
                          .enterForeground, .started, .enterBackground])
        if case .backgroundMedia = sim.machine.run { Issue.record("the guest was kept for a session whose route was lost") }
    }

    @Test func soakARouteLossKeepsThePersonsPauseThatWaitedInTheWake() {
        var sim = replay([.started, .bPlay, .silence, .enterBackground, .cmdNext, .started, .cmdPause, .routeLost,
                          .enterForeground])
        let applied = sim.apply(.resumeReturns)
        #expect(applied)
        #expect(ended(sim, Frames.b) == 1)
    }

    @Test func soakAFrameThatArrivesJustPastTheSoundWindowEntersTheGraceItAsksFor() {
        // The window ends at 3 s after the stop; the sum of the waits is a
        // rounding past it, and the frame's verdict is the machine's own: the
        // oracle may excuse a late look, not a grace that the verdict asked for.
        let sim = replay([.aSeek, .started, .enterBackground, .stopped, .wait06, .wait06, .wait06, .wait06, .wait06,
                          .aStopOnly])
        if case .backgroundMedia(.inGrace, _) = sim.machine.run {} else { Issue.record("no grace past the sound window") }
    }

    @Test func soakARouteLossThatNothingCouldEndIsNotCarriedPastItsBound() {
        // The loss was carried while the guest woke, and the person left again
        // long after the bound: the owed quiesce must not carry a Pause for it.
        let sim = replay([.enterBackground, .enterForeground, .aNoActions, .routeLost, .wait700, .enterBackground,
                          .enterForeground, .aTitle, .resumeReturns])
        #expect(ended(sim) == 0)
    }

    @Test func soakAStopQueuedForAPlaybackThatAndroidThenBeginsAfreshIsNotSent() {
        // The Stop was asked of a session that did not play; Android then
        // begins a playback of its own, which the old Stop is not for.
        let sim = replay([.aTitle, .started, .aPause, .enterBackground, .cmdToggle, .cmdStop, .aPlay, .resumeReturns])
        #expect(count(sim, .stop, to: Frames.a) == 0)
    }

    @Test func soakAnInterruptionOverASessionThePersonPausedOwesAPauseItsEndDrops() {
        // The person's Pause went out in front; the interruption that began in
        // the wake owes a Pause of its own, which its end drops unsent.
        let sim = replay([.aSeek, .cmdPause, .enterBackground, .enterForeground, .started, .intBegan, .intEndedYes,
                          .resumeReturns])
        #expect(count(sim, .pause, to: Frames.a) == 1)
    }

    @Test func soakAPauseThatTheSessionCouldNotBeAskedForIsDroppedWithTheInterruptionThatOwedIt() {
        let sim = replay([.enterBackground, .enterForeground, .aTitle, .intBegan, .aNoActions, .resumeReturns,
                          .intEndedYes, .aTitle])
        #expect(ended(sim) == 0)
    }

    @Test func soakAPlayAskedUnderAnotherSettingStillSupersedesTheStopThatWaitedInTheWake() {
        let sim = replay([.aTitle, .started, .released, .enterBackground, .cmdPlay, .cmdStop, .modePause, .cmdPlay,
                          .started, .modeMedia, .resumeReturns])
        #expect(count(sim, .stop, to: Frames.a) == 0)
    }

    @Test func soakAStopThatWaitedInTheWakeAndIsNotOfferedWhenItGoesOutStaysOwed() {
        // The Stop was asked of a session that offered it; when the wake
        // returns the session offers none. It goes out when it offers it again.
        let sim = replay([.started, .aTitle, .enterBackground, .intBegan, .cmdNext, .cmdStop, .aNoActions,
                          .resumeReturns, .aStopOnly])
        #expect(count(sim, .stop, to: Frames.a) == 1)
    }

    @Test func soakAPauseAskedUnderASettingThatPassesNoMediaIsNotQueuedForTheWake() {
        // The person's Pause came while the setting passed no media: nothing is
        // owed the session, and the wake does not send it when the setting is back.
        let sim = replay([.started, .modePause, .aSeek, .enterBackground, .aPlay, .modeMedia, .cmdNext, .modePause,
                          .started, .cmdToggle, .modeMedia, .resumeReturns])
        #expect(count(sim, .pause, to: Frames.a) == 0)
    }

    @Test func soakAQuiesceFromAWokenGuestKeepsThePauseThePersonAsked() {
        let sim = replay([.started, .aStamped, .enterBackground, .intBegan, .cmdToggle, .cmdPause, .intBegan,
                          .enterForeground, .started, .enterBackground])
        if case .backgroundMedia = sim.machine.run { Issue.record("the guest was kept with the person's Pause owed") }
    }
}
