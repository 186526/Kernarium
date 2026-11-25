// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCoreTestSupport
import Foundation
import Testing

@testable import AndariumCore

/// What the host keeps of the tool's session, and when it lets the policy see
/// it: four NOW a second, newest wins, wrapping serials, one held picture.
struct MediaBridgeModelTests {
    private func playing(
        serial: UInt32, title: String = "Song", package: String = "org.example.player", artwork: UInt32 = 0
    ) -> MediaBridgeEvent {
        .now(MediaBridgeNow(
            serial: serial,
            session: MediaBridgeNow.Playing(
                package: package, state: 3, positionMs: 1000, speed: 1, actions: 0x1_7F, usage: 1, contentType: 2,
                playbackType: 1, title: title, artist: "", album: "", durationMs: 60_000, artworkID: artwork)))
    }

    private func picture(_ id: UInt32) -> MediaBridgeEvent {
        .artwork(MediaBridgeArtwork(id: id, width: 1, height: 1, rgba: Data([1, 2, 3, 4])))
    }

    private func title(_ model: MediaBridgeModel) -> String? {
        if case .session(let session?) = model.reading.outcome { return session.title }
        return nil
    }

    @Test func nothingIsKnownUntilTheFirstNow() {
        var model = MediaBridgeModel()
        #expect(model.reading.outcome == .unreadable && !model.hasReading)
        #expect(model.receive(.hello(MediaBridgeHello(version: 1, artworkSide: 512, flags: 0)), at: 0) == .none)
        #expect(model.reading.outcome == .unreadable)
        #expect(model.receive(playing(serial: 0), at: 0) == .changed)
        #expect(model.hasReading && model.shownPackage == "org.example.player")
    }

    @Test func noSessionIsAnAnswerAndClearsTheShownPackage() {
        var model = MediaBridgeModel()
        _ = model.receive(playing(serial: 0), at: 0)
        #expect(model.receive(.now(MediaBridgeNow(serial: 1, session: nil)), at: 1) == .changed)
        #expect(model.reading.outcome == .session(nil) && model.shownPackage == nil)
    }

    @Test func atMostFourFramesAreAppliedASecondAndTheNewestWins() {
        var model = MediaBridgeModel()
        #expect(model.receive(playing(serial: 0, title: "a"), at: 10) == .changed)
        #expect(model.receive(playing(serial: 1, title: "b"), at: 10.1) == .hold(until: 10.25))
        #expect(model.receive(playing(serial: 2, title: "c"), at: 10.2) == .hold(until: 10.25))
        #expect(title(model) == "a")
        // Asked too early: still held, with the time it waits for.
        #expect(model.release(at: 10.2) == .hold(until: 10.25))
        #expect(model.release(at: 10.25) == .changed)
        #expect(title(model) == "c")
        #expect(model.release(at: 11) == .none)
        // A frame after the interval applies at once, and drops what was held.
        #expect(model.receive(playing(serial: 3, title: "d"), at: 10.3) == .hold(until: 10.5))
        #expect(model.receive(playing(serial: 4, title: "e"), at: 12) == .changed)
        #expect(title(model) == "e")
        #expect(model.release(at: 13) == .none)
    }

    @Test func aFrameOlderThanTheNewestIsDroppedAcrossTheWrap() {
        var model = MediaBridgeModel()
        _ = model.receive(playing(serial: 100, title: "new"), at: 0)
        #expect(model.receive(playing(serial: 99, title: "old"), at: 5) == .none)
        #expect(model.receive(playing(serial: 100, title: "same"), at: 5) == .changed)
        // Across the wrap: 5 comes after 4294967290.
        var wrapped = MediaBridgeModel()
        _ = wrapped.receive(playing(serial: 4_294_967_290, title: "a"), at: 0)
        #expect(wrapped.receive(playing(serial: 5, title: "b"), at: 1) == .changed)
        #expect(wrapped.receive(playing(serial: 4_294_967_291, title: "late"), at: 2) == .none)
        #expect(title(wrapped) == "b")
        #expect(MediaBridgeModel.isOlder(1, than: 2) && !MediaBridgeModel.isOlder(2, than: 1) && !MediaBridgeModel.isOlder(2, than: 2))
        #expect(MediaBridgeModel.isOlder(UInt32.max, than: 3) && !MediaBridgeModel.isOlder(3, than: UInt32.max))
        #expect(!MediaBridgeModel.isOlder(0, than: 0x8000_0000) && MediaBridgeModel.isOlder(0, than: 0x7FFF_FFFF))
    }

    @Test func aNowNamesThePictureTheHostHoldsAndNoOther() {
        var model = MediaBridgeModel()
        _ = model.receive(picture(9), at: 0)
        _ = model.receive(playing(serial: 0, artwork: 9), at: 0)
        guard case .session(let named?) = model.reading.outcome else { Issue.record("no session"); return }
        #expect(named.artworkID == 9 && model.artwork(id: 9)?.rgba == Data([1, 2, 3, 4]))
        _ = model.receive(playing(serial: 1, artwork: 10), at: 1)
        guard case .session(let other?) = model.reading.outcome else { Issue.record("no session"); return }
        #expect(other.artworkID == nil && model.artwork(id: 10) == nil)
        // Id 0 names none, even if a picture of id 0 were held.
        #expect(model.artwork(id: 0) == nil)
        // The newer picture replaces the older: one is held.
        _ = model.receive(picture(11), at: 2)
        #expect(model.artwork(id: 9) == nil && model.artwork(id: 11) != nil)
    }

    @Test func aRefusedPictureTakesTheHeldOneAway() {
        var model = MediaBridgeModel()
        _ = model.receive(picture(9), at: 0)
        _ = model.receive(.artworkRefused, at: 0.5)
        #expect(model.artwork(id: 9) == nil)
        _ = model.receive(playing(serial: 0, artwork: 9), at: 1)
        guard case .session(let session?) = model.reading.outcome else { Issue.record("no session"); return }
        #expect(session.artworkID == nil)
    }

    @Test func theSessionIsOfTheBridgeAndStatesNoUpdateTime() {
        var model = MediaBridgeModel()
        _ = model.receive(playing(serial: 0), at: 0)
        guard case .session(let session?) = model.reading.outcome else { Issue.record("no session"); return }
        #expect(session.source == .bridge && session.canSeek && session.updatedMs == 0)
        #expect(session.durationMs == 60_000 && session.playbackType == 1 && session.usage == 1)
        #expect(session.speed == 1 && session.positionMs == 1000)
        #expect(MediaBridgeModel().reading.uptimeMs == nil)
    }

    // MARK: Restarts

    @Test func eachFailureDoublesTheWaitUpToAMinuteAndEightEndTheAsking() {
        var policy = MediaBridgeRestartPolicy()
        #expect(policy.mayStart(at: 0))
        var now = 100.0
        var waits: [Double] = []
        for _ in 0..<8 {
            #expect(policy.mayStart(at: now))
            policy.ended(at: now, ran: nil, violated: false)
            waits.append(policy.wait(at: now))
            now += policy.wait(at: now)
        }
        #expect(waits == [1, 2, 4, 8, 16, 32, 60, 60])
        #expect(policy.givenUp && !policy.mayStart(at: now + 1e9))
        policy.reset()
        #expect(!policy.givenUp && policy.mayStart(at: 0))
    }

    @Test func aHealthyRunClearsTheFailures() {
        var policy = MediaBridgeRestartPolicy()
        policy.ended(at: 10, ran: nil, violated: false)
        policy.ended(at: 12, ran: 3, violated: false)
        #expect(policy.failures == 2)
        policy.ended(at: 100, ran: 10, violated: false)
        #expect(policy.failures == 0 && policy.mayStart(at: 100))
        policy.ended(at: 200, ran: 9.9, violated: false)
        #expect(policy.failures == 1 && !policy.mayStart(at: 200))
    }

    @Test func aStreamThatBrokeTheProtocolWaitsAtLeastTenSecondsAndIsNeverHealthy() {
        var policy = MediaBridgeRestartPolicy()
        policy.ended(at: 0, ran: 500, violated: true)
        #expect(policy.failures == 1 && policy.wait(at: 0) == 10)
        policy.ended(at: 10, ran: 500, violated: true)
        #expect(policy.wait(at: 10) == 10)
        policy.ended(at: 20, ran: nil, violated: true)
        #expect(policy.wait(at: 20) == 10)
        policy.ended(at: 30, ran: nil, violated: true)
        #expect(policy.wait(at: 30) == 10)
        policy.ended(at: 40, ran: nil, violated: true)
        #expect(policy.wait(at: 40) == 16)
    }
}
