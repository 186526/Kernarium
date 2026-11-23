// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// The rule of what counts as media playback, one vector for each condition
/// and for each row of the table of expected cases.
struct MediaRuleTests {
    private func verdict(
        _ session: MediaSession?, sounding: Bool = true, run: MediaRunConditions = MediaRunConditions(),
        at now: Double = 100, after: Double = 0
    ) -> MediaVerdict {
        MediaRule.verdict(run: run, state: mediaState(session, sounding: sounding, at: now), now: now + after)
    }

    // MARK: Condition 1, the run

    @Test func aNormalBootedRunDoesNotRefuse() {
        #expect(verdict(musicSession()) == .keep)
    }

    @Test func eachRunConditionRefuses() {
        #expect(verdict(musicSession(), run: .init(normalRun: false)) == .refuse(.notANormalRun))
        #expect(verdict(musicSession(), run: .init(booted: false)) == .refuse(.notBooted))
        #expect(verdict(musicSession(), run: .init(stopping: true)) == .refuse(.stopping))
        #expect(verdict(musicSession(), run: .init(pausedForSpace: true)) == .refuse(.pausedForSpace))
        #expect(verdict(musicSession(), run: .init(shuttingDown: true)) == .refuse(.shuttingDown))
    }

    @Test func theRunIsLookedAtBeforeTheSession() {
        #expect(verdict(nil, run: .init(booted: false)) == .refuse(.notBooted))
    }

    // MARK: Condition 2, the session plays

    @Test func noSessionIsNoMedia() {
        #expect(verdict(nil) == .refuse(.noSession))
    }

    @Test func theStatesThatPlay() {
        for state in [3, 4, 5, 6, 8, 9, 10, 11] {
            #expect(verdict(musicSession(state: state)) == .keep, "state \(state)")
        }
    }

    @Test func theStatesThatDoNot() {
        for state in [0, 1, 2, 7, 12, 13, 255, 1_000_000, -1, Int.max, Int.min] {
            #expect(verdict(musicSession(state: state)) == .refuse(.notPlaying), "state \(state)")
        }
    }

    // MARK: Condition 3, local playback

    @Test func castingIsNotLocal() {
        #expect(verdict(musicSession(playbackType: 2)) == .refuse(.notLocal))
        #expect(verdict(musicSession(playbackType: 0)) == .refuse(.notLocal))
        #expect(verdict(musicSession(playbackType: 3)) == .refuse(.notLocal))
    }

    // MARK: Condition 4, the usage

    @Test func unknownAndMediaUsageCount() {
        #expect(verdict(musicSession(usage: 0)) == .keep)
        #expect(verdict(musicSession(usage: 1)) == .keep)
    }

    @Test func everyOtherUsageDoesNot() {
        // Voice communication and its signalling, alarm, the notification
        // family, the assistance family, game, virtual source, assistant,
        // call assistant, emergency, safety, vehicle status, announcement,
        // and a value Android does not define.
        for usage in [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 1000, 1001, 1002, 1003, 99, -1] {
            #expect(verdict(musicSession(usage: usage)) == .refuse(.notMediaUsage), "usage \(usage)")
        }
    }

    // MARK: Condition 5, the output

    @Test func noSoundAtTheOutputIsNoMedia() {
        #expect(verdict(musicSession(), sounding: false) == .refuse(.noSound))
    }

    @Test func aStreamThatStoppedWithinThreeSecondsStillCounts() {
        var state = mediaState(musicSession(), at: 100)
        state.apply(.outputStopped, at: 110)
        for (after, expected) in [(0.0, true), (1.0, true), (3.0, true), (3.01, false), (10.0, false)] {
            #expect(MediaRule.verdict(run: .init(), state: state, now: 110 + after).keeps == expected, "\(after)")
        }
    }

    @Test func aReleasedStreamEndsTheWindowAtOnce() {
        var state = mediaState(musicSession(), at: 100)
        state.apply(.outputReleased, at: 110)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 110) == .refuse(.noSound))
    }

    @Test func aStreamThatStartedAgainCounts() {
        var state = mediaState(musicSession(), at: 100)
        state.apply(.outputStopped, at: 110)
        state.apply(.outputStarted, at: 150)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 400).keeps)
    }

    @Test func sixtySecondsOfSilenceIsNoMediaUntilTheStreamStartsAgain() {
        var state = mediaState(musicSession(), at: 100)
        state.apply(.silence, at: 160)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 161) == .refuse(.silent))
        state.apply(.outputStopped, at: 170)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 171) == .refuse(.silent))
        state.apply(.outputStarted, at: 200)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 201).keeps)
    }

    @Test func silenceOfAStoppedStreamSaysNothing() {
        var state = mediaState(musicSession(), sounding: false)
        state.apply(.silence, at: 100)
        state.apply(.outputStarted, at: 101)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 102).keeps)
    }

    @Test func interruptionAndRouteEventsDoNotTouchTheStream() {
        var state = mediaState(musicSession())
        for event in [AudioEvent.interruptionBegan, .interruptionEnded(shouldResume: true), .routeLost] {
            state.apply(event, at: 101)
        }
        #expect(MediaRule.verdict(run: .init(), state: state, now: 102).keeps)
    }

    @Test func aClockThatRunsBackwardsDoesNotExpireTheWindow() {
        var state = mediaState(musicSession(), at: 100)
        state.apply(.outputStopped, at: 110)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 50).keeps)
    }

    // MARK: The table of expected cases

    @Test func aMusicPodcastOrAudiobookAppIsKept() {
        #expect(verdict(musicSession(package: "org.example.podcasts", usage: 1)) == .keep)
    }

    @Test func aVideoAppWithASessionIsKeptAtTheEdgeAndAndroidDecidesTheRest() {
        // A video app whose playback service publishes a session, with media
        // usage: kept at the edge, then paused by Android's screen-off rules.
        #expect(verdict(musicSession(package: "org.example.video", usage: 1)) == .keep)
    }

    @Test func aVideoViewerThatPublishesNoSessionIsNotKept() {
        // The image's own gallery plays video with no media session at all,
        // so the rule sees nothing playing and the guest pauses at the edge.
        #expect(verdict(nil) == .refuse(.noSession))
    }

    @Test func aGameWithNoSessionIsNotKept() {
        #expect(verdict(nil) == .refuse(.noSession))
    }

    @Test func aGameWithASessionOfGameUsageIsNotKept() {
        #expect(verdict(musicSession(usage: 14)) == .refuse(.notMediaUsage))
    }

    @Test func aGameWithAMediaSessionIsKeptUntilItPausesItself() {
        #expect(verdict(musicSession(package: "org.example.game", usage: 1)) == .keep)
        #expect(verdict(musicSession(package: "org.example.game", state: 2)) == .refuse(.notPlaying))
    }

    @Test func aPageInABrowserWithNoSessionIsNotKept() {
        #expect(verdict(nil, sounding: true) == .refuse(.noSession))
    }

    @Test func aCallIsNotKeptWhetherOrNotItHasASession() {
        #expect(verdict(nil) == .refuse(.noSession))
        #expect(verdict(musicSession(usage: 2)) == .refuse(.notMediaUsage))
        #expect(verdict(musicSession(usage: 3)) == .refuse(.notMediaUsage))
    }

    @Test func anAlarmAndNavigationVoiceAreNotKept() {
        #expect(verdict(musicSession(usage: 4)) == .refuse(.notMediaUsage))
        #expect(verdict(musicSession(usage: 12)) == .refuse(.notMediaUsage))
    }

    @Test func aSessionStuckPlayingWithNoSoundIsNotKept() {
        #expect(verdict(musicSession(), sounding: false) == .refuse(.noSound))
    }

    @Test func castingIsNotKept() {
        #expect(verdict(musicSession(playbackType: 2)) == .refuse(.notLocal))
    }

    @Test func anAppPlayingDigitalSilenceIsNotKeptAfterSixtySeconds() {
        var state = mediaState(musicSession())
        state.apply(.silence, at: 160)
        #expect(MediaRule.verdict(run: .init(), state: state, now: 160) == .refuse(.silent))
    }

    @Test func aPausedSessionIsNotKept() {
        #expect(verdict(musicSession(state: 2)) == .refuse(.notPlaying))
    }

    // MARK: The grace period

    @Test func theGraceIsTenSecondsAndTwentyFiveWhileTheSessionWaits() {
        #expect(MediaRule.grace(for: nil) == 10)
        #expect(MediaRule.grace(for: musicSession(state: 2)) == 10)
        #expect(MediaRule.grace(for: musicSession(state: 3)) == 10)
        #expect(MediaRule.grace(for: musicSession(state: AndroidPlayback.buffering)) == 25)
        #expect(MediaRule.grace(for: musicSession(state: AndroidPlayback.connecting)) == 25)
        #expect(MediaRule.grace(for: musicSession(state: AndroidPlayback.skippingToNext)) == 10)
    }
}

struct MediaStateTests {
    @Test func aSessionThatPlayedKeepsItsCardForTenMinutes() {
        var state = MediaState()
        state.update(session: musicSession(), at: 100)
        state.update(session: musicSession(state: 2), at: 200)
        #expect(state.cardIsKept(at: 200))
        #expect(state.cardIsKept(at: 100 + 600))
        #expect(!state.cardIsKept(at: 100 + 600.5))
    }

    @Test func aSessionThatNeverPlayedHasNoCard() {
        var state = MediaState()
        state.update(session: musicSession(state: 2), at: 100)
        #expect(!state.cardIsKept(at: 101))
    }

    @Test func anotherAppsPausedSessionDoesNotInheritTheCard() {
        var state = MediaState()
        state.update(session: musicSession(package: "com.example.a"), at: 100)
        state.update(session: musicSession(package: "com.example.b", state: 2), at: 101)
        #expect(!state.cardIsKept(at: 102))
    }

    @Test func aSessionThatGoesTakesTheCardWithIt() {
        var state = MediaState()
        state.update(session: musicSession(), at: 100)
        state.update(session: nil, at: 101)
        state.update(session: musicSession(state: 2), at: 102)
        #expect(!state.cardIsKept(at: 103))
    }

    @Test func castingAndGameUsageNeverEarnACard() {
        var state = MediaState()
        state.update(session: musicSession(playbackType: 2), at: 100)
        state.update(session: musicSession(state: 2, playbackType: 2), at: 101)
        #expect(!state.cardIsKept(at: 102))
        state.update(session: musicSession(usage: 14), at: 103)
        state.update(session: musicSession(state: 2, usage: 14), at: 104)
        #expect(!state.cardIsKept(at: 105))
    }

    @Test func resetForgetsEverything() {
        var state = mediaState(musicSession())
        state.reset()
        #expect(state == MediaState())
    }

    @Test func aPackageNameIsValidatedByTheShapeAndroidGivesIt() {
        for good in ["com.example.app", "a.b", "com.example.app_2", "_x.y", "Com.Example", "single", "a1.b2"] {
            #expect(MediaSession.isPackageName(good), "\(good)")
        }
        for bad in ["", ".", "a.", ".a", "a..b", "1a.b", "a.1b", "a b", "a/b", "a-b", "é.x", "a.b\n", "a.b\0",
                    String(repeating: "a", count: 256), "../x"] {
            #expect(!MediaSession.isPackageName(bad), "\(bad)")
        }
        #expect(MediaSession.isPackageName(String(repeating: "a", count: 255)))
    }

    @Test func thePositionIsCarriedForwardWhilePlayingAndBounded() {
        let playing = musicSession(positionMs: 10_000, updatedMs: 5_000, speed: 2)
        #expect(playing.elapsedSeconds(atUptimeMs: 8_000) == 16)
        #expect(playing.elapsedSeconds(atUptimeMs: nil) == 10)
        #expect(playing.elapsedSeconds(atUptimeMs: 4_000) == 10)
        // A day at most, whatever the figures say.
        let stale = musicSession(positionMs: 0, updatedMs: 1)
        #expect(stale.elapsedSeconds(atUptimeMs: Int64.max) == 86_400.0)
        #expect(musicSession(state: 2, positionMs: 10_000, updatedMs: 5_000).elapsedSeconds(atUptimeMs: 99_000) == 10)
        #expect(musicSession(positionMs: -1).elapsedSeconds(atUptimeMs: 1) == nil)
        let bounded = musicSession(positionMs: 59_000, updatedMs: 1_000, durationMs: 60_000)
        #expect(bounded.elapsedSeconds(atUptimeMs: 31_000) == 60)
    }

    @Test func theRateIsTheSpeedWhilePlayingAndZeroOtherwise() {
        #expect(musicSession(speed: 1.5).playbackRate == 1.5)
        #expect(musicSession(state: 2, speed: 1.5).playbackRate == 0)
        #expect(musicSession(speed: 0).playbackRate == 1)
        #expect(musicSession(speed: -2).playbackRate == 1)
        #expect(musicSession(speed: .nan).playbackRate == 1)
        #expect(musicSession(speed: .infinity).playbackRate == 1)
        #expect(musicSession(speed: 1e9).playbackRate == 16)
        // A session that waits stands still, whatever its speed says.
        #expect(musicSession(state: AndroidPlayback.buffering, speed: 1).playbackRate == 0)
        #expect(musicSession(state: AndroidPlayback.connecting, speed: 1).playbackRate == 0)
        #expect(musicSession(state: AndroidPlayback.skippingToNext, speed: 1).playbackRate == 1)
        #expect(musicSession(state: AndroidPlayback.fastForwarding, speed: 2).playbackRate == 2)
    }
}
