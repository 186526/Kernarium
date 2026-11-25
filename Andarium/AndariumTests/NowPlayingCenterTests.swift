// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import MediaPlayer
import Testing
import UIKit
@testable import Andarium

/// The Now Playing card and the remote commands, through the seams the
/// system's own centers sit behind: what is written, when, and what the
/// handler receives.
@MainActor
private final class FakeInfo: NowPlayingInfoSink {
    private(set) var writes = 0
    var info: [String: Any]? {
        didSet { writes += 1 }
    }
    var state: MPNowPlayingPlaybackState = .unknown
}

@MainActor
private final class FakeSurface: RemoteCommandSurface {
    private(set) var enabled: RemoteCommands = []
    private(set) var card: RemoteCardBinding?
    var handler: (@MainActor (RemoteCommand, RemoteCardBinding?) -> Void)?
    func enable(_ commands: RemoteCommands) { enabled = commands }
    func deliver(to handler: @escaping @MainActor (RemoteCommand, RemoteCardBinding?) -> Void) { self.handler = handler }
    func showsCard(_ card: RemoteCardBinding?) { self.card = card }

    /// What the system does: the card is read when the command is delivered,
    /// and the main queue takes the command later (the returned step).
    func deliverNow(_ command: RemoteCommand) -> @MainActor () -> Void {
        let card = card
        return { [handler] in handler?(command, card) }
    }
}

@MainActor
private final class FakeHandle: PauseTimerHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

/// Timers that run when the test moves time.
@MainActor
private final class FakeTimers: PauseTimers {
    private var entries: [(due: Double, action: @MainActor () -> Void, handle: FakeHandle)] = []
    var now = 100.0

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        let handle = FakeHandle()
        entries.append((now + seconds, action, handle))
        return handle
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle { FakeHandle() }

    var pending: Int { entries.filter { !$0.handle.cancelled }.count }

    func advance(by seconds: Double) {
        let target = now + seconds
        while let next = entries.filter({ !$0.handle.cancelled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            entries.removeAll { $0.handle === next.handle }
            next.action()
        }
        now = target
    }
}

@MainActor
private final class FakeApps: MediaAppLookup {
    var labels: [String: String] = [:]
    var icons: [String: UIImage] = [:]
    private(set) var iconLookups = 0
    func label(forPackage package: String) -> String? { labels[package] }
    func icon(forPackage package: String) -> UIImage? {
        iconLookups += 1
        return icons[package]
    }
}

@MainActor
private struct Rig {
    let info = FakeInfo()
    let surface = FakeSurface()
    let apps = FakeApps()
    let center: NowPlayingCenter
    let received = Received()
    let timers = FakeTimers()

    @MainActor
    final class Received {
        var commands: [RemoteCommand] = []
        var cards: [RemoteCardBinding?] = []
    }

    init() {
        let received = received
        center = NowPlayingCenter(
            sink: info, surface: surface, apps: apps, timers: timers,
            handler: { command, card in
                received.commands.append(command)
                received.cards.append(card)
            })
    }

    static let package = "com.example.music"

    static func session(
        title: String = "Tone", state: Int = AndroidPlayback.playing, positionMs: Int64 = 1_000,
        actions: MediaActions = [.play, .pause, .skipToNext, .skipToPrevious]
    ) -> MediaSession {
        MediaSession(
            package: package, state: state, positionMs: positionMs, speed: 1, updatedMs: 0, actions: actions,
            usage: 1, playbackType: MediaSession.localPlayback, title: title, artist: "Probe", album: "Album",
            durationMs: -1, artworkID: nil, source: .dump)
    }

    /// The card for `session` as the policy decides it, with sound reaching
    /// the output.
    static func plan(_ session: MediaSession, now: Double = 100, label: String? = nil) -> NowPlayingPlan? {
        var state = MediaState()
        state.update(session: session, uptimeMs: nil, at: now)
        state.apply(.outputStarted, at: now)
        return NowPlayingPlan.make(state: state, mode: .media, now: now, appLabel: label)
    }
}

@MainActor
struct NowPlayingCenterTests {
    @Test func aPlayingSessionShowsItsCardAndOnlyTheCommandsItOffers() throws {
        let rig = Rig()
        // Before any card, no control is drawn.
        #expect(rig.surface.enabled == [])
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 1)
        let info = try #require(rig.info.info)
        #expect(info[MPMediaItemPropertyTitle] as? String == "Tone")
        #expect(info[MPMediaItemPropertyArtist] as? String == "Probe")
        #expect(info[MPMediaItemPropertyAlbumTitle] as? String == "Album")
        #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 1)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
        #expect(info[MPNowPlayingInfoPropertyMediaType] as? UInt == MPNowPlayingInfoMediaType.audio.rawValue)
        #expect(rig.info.state == .playing)
        #expect(rig.surface.enabled == [.play, .pause, .togglePlayPause, .nextTrack, .previousTrack])
    }

    @Test func aPausedSessionShowsPausedWithARateOfZero() throws {
        let rig = Rig()
        // It played, and the person paused it: its card stays, paused.
        var state = MediaState()
        state.update(session: Rig.session(), uptimeMs: nil, at: 100)
        state.apply(.outputStarted, at: 100)
        state.update(session: Rig.session(state: AndroidPlayback.paused), uptimeMs: nil, at: 105)
        state.apply(.outputStopped, at: 105)
        let plan = try #require(NowPlayingPlan.make(state: state, mode: .media, now: 106))
        #expect(plan.playback == .paused)
        rig.center.show(plan, now: 106, run: 1)
        #expect(rig.info.state == .paused)
        #expect(rig.info.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }

    @Test func noPlanTakesTheCardAndEveryCommandAway() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 1)
        rig.center.show(nil, now: 101, run: 1)
        #expect(rig.info.info == nil)
        #expect(rig.info.state == .stopped)
        #expect(rig.surface.enabled == [])
        #expect(rig.center.current == nil)
    }

    @Test func clearTakesAnythingAwayAndTheNextPlanIsShownAgain() {
        let rig = Rig()
        let plan = Rig.plan(Rig.session())
        rig.center.show(plan, now: 100, run: 1)
        rig.center.clear()
        #expect(rig.info.info == nil)
        #expect(rig.surface.enabled == [])
        rig.center.show(plan, now: 100, run: 1)
        #expect(rig.info.info != nil)
        #expect(rig.center.current == plan)
    }

    @Test func theCardIsWrittenOnlyWhenSomethingOtherThanTimeChanged() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(), now: 100), now: 100, run: 1)
        let first = rig.info.writes
        // Ten seconds later at the extrapolated position: iOS runs the clock.
        rig.center.show(Rig.plan(Rig.session(positionMs: 11_000), now: 110), now: 110, run: 1)
        #expect(rig.info.writes == first)
        // A seek is a change.
        rig.center.show(Rig.plan(Rig.session(positionMs: 61_000), now: 120), now: 120, run: 1)
        #expect(rig.info.writes == first + 1)
        // So is a new title.
        rig.center.show(Rig.plan(Rig.session(title: "Next", positionMs: 71_000), now: 130), now: 130, run: 1)
        #expect(rig.info.writes == first + 2)
    }

    @Test func aCommandFromIOSReachesTheHandler() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 1)
        rig.surface.handler?(.nextTrack, nil)
        rig.surface.handler?(.skipForward(seconds: 15), nil)
        #expect(rig.received.commands == [.nextTrack, .skipForward(seconds: 15)])
    }

    @Test func anEmptyTitleIsStoodForByTheLabelOfTheAndroidApp() {
        let rig = Rig()
        rig.apps.labels[Rig.package] = "Example Music"
        let label = rig.center.appLabel(for: Rig.package)
        #expect(label == "Example Music")
        #expect(rig.center.appLabel(for: nil) == nil)
        #expect(rig.center.appLabel(for: "com.example.unknown") == nil)
        rig.center.show(Rig.plan(Rig.session(title: ""), label: label), now: 100, run: 1)
        #expect(rig.info.info?[MPMediaItemPropertyTitle] as? String == "Example Music")
    }

    @Test func theArtworkIsTheIconOfTheAndroidAppLookedUpOncePerPackage() throws {
        let rig = Rig()
        rig.apps.icons[Rig.package] = UIImage(systemName: "music.note")
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100, run: 1)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        rig.center.show(Rig.plan(Rig.session(title: "Two")), now: 101, run: 1)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        #expect(rig.apps.iconLookups == 1)
    }

    @Test func anAppWithoutAnIconGivesNoArtworkAndiOSDrawsItsOwn() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 1)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] == nil)
    }

    // MARK: A command is for the card it was given for

    @Test func aCommandCarriesTheCardThatStoodWhenTheSystemDeliveredIt() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 3)
        let taken = rig.surface.deliverNow(.pause)
        // Another session becomes the card before the main queue takes it.
        var other = Rig.session(title: "Other")
        other.package = "com.example.other"
        rig.center.show(Rig.plan(other, now: 101), now: 101, run: 3)
        taken()
        #expect(rig.received.commands == [.pause])
        #expect(rig.received.cards == [RemoteCardBinding(package: Rig.package, run: 3)])
        #expect(rig.surface.card == RemoteCardBinding(package: "com.example.other", run: 3))
    }

    @Test func noCardIsNoBindingAndClearTakesTheBindingAway() {
        let rig = Rig()
        #expect(rig.surface.card == nil)
        rig.center.show(Rig.plan(Rig.session()), now: 100, run: 1)
        #expect(rig.surface.card == RemoteCardBinding(package: Rig.package, run: 1))
        rig.center.show(nil, now: 101, run: 1)
        #expect(rig.surface.card == nil)
        rig.center.show(Rig.plan(Rig.session()), now: 102, run: 1)
        rig.center.clear()
        #expect(rig.surface.card == nil)
    }

    @Test func theBindingFollowsTheGuestRunWhenTheCardIsTheSame() {
        let rig = Rig()
        let plan = Rig.plan(Rig.session())
        rig.center.show(plan, now: 100, run: 3)
        rig.center.show(plan, now: 100, run: 4)
        #expect(rig.surface.card == RemoteCardBinding(package: Rig.package, run: 4))
    }

    // MARK: Writes to iOS are rate-limited, and the last state wins

    @Test func eightChangesAtOneInstantAreOneWriteAndTheLastStateAfterTheInterval() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100, run: 1)
        let first = rig.info.writes
        for index in 2...9 {
            rig.center.show(Rig.plan(Rig.session(title: "Title \(index)")), now: 100, run: 1)
        }
        #expect(rig.info.writes == first)
        #expect(rig.info.info?[MPMediaItemPropertyTitle] as? String == "One")
        #expect(rig.timers.pending == 1)
        // When the interval is up the owner decides the plan again: what is
        // true then is what is shown.
        rig.center.refresh = { [center = rig.center] in
            center.show(Rig.plan(Rig.session(title: "Title 9")), now: 101.01, run: 1)
        }
        rig.timers.advance(by: 1.1)
        #expect(rig.info.writes == first + 1)
        #expect(rig.info.info?[MPMediaItemPropertyTitle] as? String == "Title 9")
    }

    @Test func aChangeAfterTheIntervalIsWrittenAtOnce() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100, run: 1)
        let first = rig.info.writes
        rig.center.show(Rig.plan(Rig.session(title: "Two")), now: 101.2, run: 1)
        #expect(rig.info.writes == first + 1)
        #expect(rig.timers.pending == 0)
    }

    @Test func aChangeThatSettlesBackToWhatIsShownWritesNothing() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100, run: 1)
        let first = rig.info.writes
        rig.center.show(Rig.plan(Rig.session(title: "Two")), now: 100.2, run: 1)
        rig.center.refresh = { [center = rig.center] in
            center.show(Rig.plan(Rig.session(title: "One")), now: 101.01, run: 1)
        }
        rig.timers.advance(by: 1.1)
        #expect(rig.info.writes == first)
    }

    @Test func clearCancelsAChangeThatWaits() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100, run: 1)
        rig.center.show(Rig.plan(Rig.session(title: "Two")), now: 100.2, run: 1)
        #expect(rig.timers.pending == 1)
        rig.center.clear()
        #expect(rig.timers.pending == 0)
    }
}
