// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct NowPlayingPublicationTests {
    /// `shouldPublish` mutates, which `#expect` cannot hold: check it here.
    private func publish(
        _ publication: inout NowPlayingPublication, _ plan: NowPlayingPlan?, now: Double, expecting: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let answer = publication.shouldPublish(plan, now: now)
        #expect(answer == expecting, sourceLocation: sourceLocation)
    }

    private func plan(
        state: Int = AndroidPlayback.playing, title: String = "Tone", position: Int64 = 1_000, sounding: Bool = true,
        now: Double = 100
    ) -> NowPlayingPlan? {
        NowPlayingPlan.make(
            state: mediaState(musicSession(state: state, title: title, positionMs: position), sounding: sounding, at: now),
            mode: .media, now: now)
    }

    @Test func theFirstPlanIsPublishedAndTheSameOneIsNot() {
        var publication = NowPlayingPublication()
        publish(&publication, plan(), now: 100, expecting: true)
        publish(&publication, plan(), now: 100, expecting: false)
    }

    @Test func noCardIsPublishedOnlyAfterACard() {
        var publication = NowPlayingPublication()
        publish(&publication, nil, now: 100, expecting: false)
        publish(&publication, plan(), now: 100, expecting: true)
        publish(&publication, nil, now: 101, expecting: true)
        publish(&publication, nil, now: 102, expecting: false)
    }

    @Test func thePassingOfTimeIsNotAChangeWhilePlaying() {
        var publication = NowPlayingPublication()
        let state = mediaState(musicSession(positionMs: 1_000), at: 100)
        publish(&publication, NowPlayingPlan.make(state: state, mode: .media, now: 100), now: 100, expecting: true)
        // Ten seconds later the position is ten seconds on, as iOS has it.
        publish(&publication, NowPlayingPlan.make(state: state, mode: .media, now: 110), now: 110, expecting: false)
    }

    @Test func aSeekOrASkipIsAChange() {
        var publication = NowPlayingPublication()
        var state = mediaState(musicSession(positionMs: 1_000), at: 100)
        publish(&publication, NowPlayingPlan.make(state: state, mode: .media, now: 100), now: 100, expecting: true)
        // The position is ten seconds on where the clock says two have passed.
        state.update(session: musicSession(positionMs: 11_000), at: 102)
        publish(&publication, NowPlayingPlan.make(state: state, mode: .media, now: 102), now: 102, expecting: true)
    }

    @Test func aFieldTheStateOrTheCommandsAreAChange() {
        var publication = NowPlayingPublication()
        _ = publication.shouldPublish(plan(), now: 100)
        publish(&publication, plan(title: "Other"), now: 101, expecting: true)
        publish(&publication, plan(state: AndroidPlayback.paused, sounding: false), now: 102, expecting: true)
    }

    @Test func resetPublishesTheNextPlanAgain() {
        var publication = NowPlayingPublication()
        _ = publication.shouldPublish(plan(), now: 100)
        publication.reset()
        publish(&publication, plan(), now: 100, expecting: true)
    }

    @Test func wouldPublishAnswersAsShouldPublishDoesAndRemembersNothing() {
        var publication = NowPlayingPublication()
        #expect(publication.wouldPublish(plan(), now: 100))
        // Asked twice, it says the same: it published nothing.
        #expect(publication.wouldPublish(plan(), now: 100))
        publish(&publication, plan(), now: 100, expecting: true)
        #expect(!publication.wouldPublish(plan(), now: 100))
        #expect(publication.wouldPublish(plan(title: "Next"), now: 101))
        #expect(!publication.wouldPublish(plan(), now: 101))
    }
}
