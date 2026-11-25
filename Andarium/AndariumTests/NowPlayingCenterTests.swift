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
    var handler: (@MainActor (RemoteCommand) -> Void)?
    func enable(_ commands: RemoteCommands) { enabled = commands }
    func deliver(to handler: @escaping @MainActor (RemoteCommand) -> Void) { self.handler = handler }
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
private final class FakeAlbumArt: AlbumArtLookup {
    var images: [UInt32: UIImage] = [:]
    private(set) var lookups: [UInt32] = []
    func albumArt(id: UInt32) -> UIImage? {
        lookups.append(id)
        return images[id]
    }
}

@MainActor
private struct Rig {
    let info = FakeInfo()
    let surface = FakeSurface()
    let apps = FakeApps()
    let center: NowPlayingCenter
    let received = Received()

    @MainActor
    final class Received {
        var commands: [RemoteCommand] = []
    }

    init() {
        let received = received
        center = NowPlayingCenter(
            sink: info, surface: surface, apps: apps, handler: { received.commands.append($0) })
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
        rig.center.show(Rig.plan(Rig.session()), now: 100)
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
        rig.center.show(plan, now: 106)
        #expect(rig.info.state == .paused)
        #expect(rig.info.info?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }

    @Test func noPlanTakesTheCardAndEveryCommandAway() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100)
        rig.center.show(nil, now: 101)
        #expect(rig.info.info == nil)
        #expect(rig.info.state == .stopped)
        #expect(rig.surface.enabled == [])
        #expect(rig.center.current == nil)
    }

    @Test func clearTakesAnythingAwayAndTheNextPlanIsShownAgain() {
        let rig = Rig()
        let plan = Rig.plan(Rig.session())
        rig.center.show(plan, now: 100)
        rig.center.clear()
        #expect(rig.info.info == nil)
        #expect(rig.surface.enabled == [])
        rig.center.show(plan, now: 100)
        #expect(rig.info.info != nil)
        #expect(rig.center.current == plan)
    }

    @Test func theCardIsWrittenOnlyWhenSomethingOtherThanTimeChanged() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session(), now: 100), now: 100)
        let first = rig.info.writes
        // Ten seconds later at the extrapolated position: iOS runs the clock.
        rig.center.show(Rig.plan(Rig.session(positionMs: 11_000), now: 110), now: 110)
        #expect(rig.info.writes == first)
        // A seek is a change.
        rig.center.show(Rig.plan(Rig.session(positionMs: 61_000), now: 120), now: 120)
        #expect(rig.info.writes == first + 1)
        // So is a new title.
        rig.center.show(Rig.plan(Rig.session(title: "Next", positionMs: 71_000), now: 130), now: 130)
        #expect(rig.info.writes == first + 2)
    }

    @Test func aCommandFromIOSReachesTheHandler() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100)
        rig.surface.handler?(.nextTrack)
        rig.surface.handler?(.skipForward(seconds: 15))
        #expect(rig.received.commands == [.nextTrack, .skipForward(seconds: 15)])
    }

    @Test func anEmptyTitleIsStoodForByTheLabelOfTheAndroidApp() {
        let rig = Rig()
        rig.apps.labels[Rig.package] = "Example Music"
        let label = rig.center.appLabel(for: Rig.package)
        #expect(label == "Example Music")
        #expect(rig.center.appLabel(for: nil) == nil)
        #expect(rig.center.appLabel(for: "com.example.unknown") == nil)
        rig.center.show(Rig.plan(Rig.session(title: ""), label: label), now: 100)
        #expect(rig.info.info?[MPMediaItemPropertyTitle] as? String == "Example Music")
    }

    @Test func theArtworkIsTheIconOfTheAndroidAppLookedUpOncePerPackage() throws {
        let rig = Rig()
        rig.apps.icons[Rig.package] = UIImage(systemName: "music.note")
        rig.center.show(Rig.plan(Rig.session(title: "One")), now: 100)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        rig.center.show(Rig.plan(Rig.session(title: "Two")), now: 101)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        #expect(rig.apps.iconLookups == 1)
    }

    @Test func theAlbumArtTheToolSentIsTheCardsPictureAndTheIconStandsInWhereItIsGone() throws {
        let rig = Rig()
        let albumArt = FakeAlbumArt()
        let picture = try #require(UIImage(systemName: "photo"))
        albumArt.images[7] = picture
        rig.center.albumArt = albumArt
        rig.apps.icons[Rig.package] = UIImage(systemName: "music.note")
        var session = Rig.session(title: "One")
        session.artworkID = 7
        session.source = .bridge
        rig.center.show(Rig.plan(session), now: 100)
        #expect(albumArt.lookups == [7])
        #expect(rig.apps.iconLookups == 0)
        let artwork = rig.info.info?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        #expect(artwork?.bounds.size == picture.size)
        // The picture is no longer held (the stream ended): the app's icon.
        albumArt.images[7] = nil
        session.title = "Two"
        rig.center.show(Rig.plan(session), now: 101)
        #expect(rig.apps.iconLookups == 1)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        // Without a bridge at all, an id names nothing.
        rig.center.albumArt = nil
        session.title = "Three"
        rig.center.show(Rig.plan(session), now: 102)
        #expect(albumArt.lookups.count == 2)
    }

    @Test func anAppWithoutAnIconGivesNoArtworkAndiOSDrawsItsOwn() {
        let rig = Rig()
        rig.center.show(Rig.plan(Rig.session()), now: 100)
        #expect(rig.info.info?[MPMediaItemPropertyArtwork] == nil)
    }
}
