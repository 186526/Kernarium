// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct NowPlayingPlanTests {
    private func plan(
        _ session: MediaSession?, mode: BackgroundMode = .media, now: Double = 100, uptimeMs: Int64? = nil,
        appLabel: String? = nil, sounding: Bool = true
    ) -> NowPlayingPlan? {
        NowPlayingPlan.make(
            state: mediaState(session, sounding: sounding), mode: mode, now: now, uptimeMs: uptimeMs,
            appLabel: appLabel)
    }

    // MARK: When a card shows

    @Test func aPlayingSessionHasACard() throws {
        let card = try #require(plan(musicSession(), uptimeMs: 3_000))
        #expect(card.package == "com.example.music")
        #expect(card.title == "Tone" && card.artist == "Probe" && card.album == "Album")
        #expect(card.playback == .playing)
        #expect(card.rate == 1)
        #expect(card.durationSeconds == nil)
        #expect(!card.isLiveStream)
    }

    @Test func thePauseModeShowsNothing() {
        #expect(plan(musicSession(), mode: .pause) == nil)
        for mode in [BackgroundMode.media, .pictureInPicture, .keepRunning] {
            #expect(plan(musicSession(), mode: mode) != nil)
        }
    }

    @Test func noSessionNoCard() {
        #expect(plan(nil) == nil)
    }

    @Test func castingAndOtherUsageHaveNoCard() {
        #expect(plan(musicSession(playbackType: 2)) == nil)
        #expect(plan(musicSession(usage: 14)) == nil)
        #expect(plan(musicSession(usage: 2)) == nil)
    }

    @Test func aPausedSessionKeepsItsCardForTenMinutes() throws {
        var state = MediaState()
        state.update(session: musicSession(), at: 100)
        state.update(session: musicSession(state: 2), at: 200)
        let card = try #require(NowPlayingPlan.make(state: state, mode: .media, now: 300))
        #expect(card.playback == .paused)
        #expect(card.rate == 0)
        #expect(NowPlayingPlan.make(state: state, mode: .media, now: 100 + 600) != nil)
        #expect(NowPlayingPlan.make(state: state, mode: .media, now: 100 + 601) == nil)
    }

    @Test func aPausedSessionThatNeverPlayedHasNoCard() {
        var state = MediaState()
        state.update(session: musicSession(state: 2), at: 100)
        #expect(NowPlayingPlan.make(state: state, mode: .media, now: 101) == nil)
    }

    @Test func aSessionThatSaysPlayingWithNoSoundShowsPaused() throws {
        let card = try #require(plan(musicSession(), sounding: false))
        #expect(card.playback == .paused)
        #expect(card.rate == 0)
    }

    // MARK: Text

    @Test func theTextIsSanitised() throws {
        let card = try #require(plan(musicSession(
            title: "  evil\u{202E}gpj.exe\n", artist: "\u{200B}Artist\u{0}", album: "\u{202E}")))
        #expect(card.title == "evilgpj.exe")
        #expect(card.artist == "Artist")
        #expect(card.album == nil)
    }

    @Test func anEmptyTitleTakesTheAppsLabelElseIsLeftOut() throws {
        #expect(try #require(plan(musicSession(title: ""), appLabel: "Twelve")).title == "Twelve")
        #expect(try #require(plan(musicSession(title: "\u{202E}"), appLabel: "Tw\u{202E}elve")).title == "Twelve")
        #expect(try #require(plan(musicSession(title: ""), appLabel: nil)).title == nil)
        #expect(try #require(plan(musicSession(title: ""), appLabel: "\u{200B}")).title == nil)
    }

    // MARK: Position, duration, artwork

    @Test func thePositionIsCarriedForwardFromTheDump() throws {
        let card = try #require(plan(musicSession(positionMs: 10_000, updatedMs: 1_000), uptimeMs: 4_000))
        #expect(card.elapsedSeconds == 13)
    }

    @Test func aPausedPositionStandsStill() throws {
        let card = try #require(plan(
            musicSession(state: 3, positionMs: 10_000, updatedMs: 1_000, speed: 2), uptimeMs: 4_000))
        #expect(card.elapsedSeconds == 16)
        var state = mediaState(musicSession(positionMs: 10_000, updatedMs: 1_000), at: 100)
        state.update(session: musicSession(state: 2, positionMs: 10_000, updatedMs: 1_000), at: 101)
        #expect(NowPlayingPlan.make(state: state, mode: .media, now: 102, uptimeMs: 99_000)?.elapsedSeconds == 10)
    }

    @Test func theBridgeGivesADurationAndALiveStreamHasNone() throws {
        let known = try #require(plan(musicSession(durationMs: 180_000, source: .bridge)))
        #expect(known.durationSeconds == 180)
        #expect(!known.isLiveStream)
        let live = try #require(plan(musicSession(durationMs: -1, source: .bridge)))
        #expect(live.durationSeconds == nil)
        #expect(live.isLiveStream)
        let dump = try #require(plan(musicSession(durationMs: -1, source: .dump)))
        #expect(!dump.isLiveStream)
    }

    @Test func artworkIsTheAlbumArtElseTheAppsIcon() throws {
        #expect(try #require(plan(musicSession(artworkID: 7, source: .bridge))).artwork == .albumArt(id: 7))
        #expect(try #require(plan(musicSession())).artwork == .appIcon(package: "com.example.music"))
    }

    // MARK: The actions

    private func commands(_ actions: MediaActions, source: MediaSession.Source = .dump, duration: Int64 = -1)
        -> RemoteCommands
    {
        NowPlayingPlan.commands(for: musicSession(actions: actions, durationMs: duration, source: source))
    }

    @Test func eachActionTurnsItsCommandOn() {
        #expect(commands([]) == [])
        #expect(commands([.play]) == [.play, .togglePlayPause])
        #expect(commands([.pause]) == [.pause, .togglePlayPause])
        #expect(commands([.playPause]) == [.play, .pause, .togglePlayPause])
        #expect(commands([.play, .pause]) == [.play, .pause, .togglePlayPause])
        #expect(commands([.skipToNext]) == [.nextTrack])
        #expect(commands([.skipToPrevious]) == [.previousTrack])
        #expect(commands([.stop]) == [.stop])
        #expect(commands([.play, .pause, .skipToNext, .skipToPrevious]) ==
                [.play, .pause, .togglePlayPause, .nextTrack, .previousTrack])
    }

    @Test func fastForwardAndRewindAreSkipsForASessionWithNoNextOrPrevious() {
        #expect(commands([.fastForward, .rewind]) == [.skipForward, .skipBackward])
        #expect(commands([.fastForward]) == [.skipForward])
        #expect(commands([.rewind]) == [.skipBackward])
        #expect(commands([.fastForward, .rewind, .skipToNext]) == [.nextTrack])
        #expect(commands([.fastForward, .rewind, .skipToPrevious]) == [.previousTrack])
    }

    @Test func seekingNeedsTheBridge() {
        #expect(commands([.seekTo]) == [])
        #expect(commands([.seekTo], source: .bridge) == [.skipForward, .skipBackward])
        #expect(commands([.seekTo], source: .bridge, duration: 60_000) ==
                [.skipForward, .skipBackward, .changePlaybackPosition])
        #expect(commands([.seekTo, .skipToNext], source: .bridge, duration: 60_000) ==
                [.nextTrack, .changePlaybackPosition])
        #expect(commands([.seekTo, .fastForward], source: .dump, duration: 60_000) == [.skipForward])
    }

    @Test func bitsTheHostDoesNotNameChangeNothing() {
        #expect(commands(MediaActions(rawValue: ~UInt64(0x37F))) == [])
        #expect(commands(MediaActions(rawValue: UInt64.max)).contains(.play))
    }

    // MARK: A command and what it asks of Android

    private func op(_ command: RemoteCommand, _ session: MediaSession) -> AndroidMediaOp? {
        NowPlayingPlan.op(for: command, session: session)
    }

    @Test func theToggleIsDecidedFromTheStateTheHostKnows() {
        let playing = musicSession(state: 3)
        let paused = musicSession(state: 2)
        #expect(op(.togglePlayPause, playing) == .pause)
        #expect(op(.togglePlayPause, paused) == .play)
        #expect(op(.togglePlayPause, musicSession(state: AndroidPlayback.buffering)) == .pause)
    }

    @Test func aCommandTheSessionDoesNotOfferAsksNothing() {
        let onlyPlay = musicSession(actions: [.play])
        #expect(op(.pause, onlyPlay) == nil)
        #expect(op(.nextTrack, onlyPlay) == nil)
        #expect(op(.stop, onlyPlay) == nil)
        #expect(op(.changePlaybackPosition(seconds: 5), onlyPlay) == nil)
        #expect(op(.play, onlyPlay) == .play)
    }

    @Test func eachCommandMapsToItsOp() {
        let everything = musicSession(actions: [.play, .pause, .skipToNext, .skipToPrevious, .stop])
        #expect(op(.play, everything) == .play)
        #expect(op(.pause, everything) == .pause)
        #expect(op(.nextTrack, everything) == .next)
        #expect(op(.previousTrack, everything) == .previous)
        #expect(op(.stop, everything) == .stop)
    }

    @Test func aSkipIsTheFastForwardKeyOrASeekByTheInterval() {
        let keys = musicSession(actions: [.fastForward, .rewind])
        #expect(op(.skipForward(seconds: 15), keys) == .fastForward)
        #expect(op(.skipBackward(seconds: 15), keys) == .rewind)
        let seeks = musicSession(actions: [.seekTo], positionMs: 100_000, durationMs: 200_000, source: .bridge)
        #expect(op(.skipForward(seconds: 15), seeks) == .seek(positionMs: 115_000))
        #expect(op(.skipBackward(seconds: 15), seeks) == .seek(positionMs: 85_000))
        let near = musicSession(actions: [.seekTo], positionMs: 5_000, durationMs: 200_000, source: .bridge)
        #expect(op(.skipBackward(seconds: 15), near) == .seek(positionMs: 0))
        let end = musicSession(actions: [.seekTo], positionMs: 195_000, durationMs: 200_000, source: .bridge)
        #expect(op(.skipForward(seconds: 15), end) == .seek(positionMs: 200_000))
    }

    @Test func aSeekIsBoundedWhateverTheCommandAsks() {
        let session = musicSession(actions: [.seekTo], positionMs: 100_000, durationMs: 200_000, source: .bridge)
        #expect(op(.changePlaybackPosition(seconds: 50), session) == .seek(positionMs: 50_000))
        #expect(op(.changePlaybackPosition(seconds: -50), session) == .seek(positionMs: 0))
        #expect(op(.changePlaybackPosition(seconds: 1e30), session) == .seek(positionMs: 200_000))
        #expect(op(.changePlaybackPosition(seconds: .nan), session) == nil)
        #expect(op(.changePlaybackPosition(seconds: .infinity), session) == nil)
        #expect(op(.skipForward(seconds: .nan), session) == .seek(positionMs: 115_000))
        #expect(op(.skipForward(seconds: 1e30), session) == .seek(positionMs: 200_000))
        #expect(op(.skipForward(seconds: -3), session) == .seek(positionMs: 101_000))
    }

    @Test func theDumpKeywordsAreThoseOfTheShellCommand() {
        #expect(AndroidMediaOp.play.dispatchKeyword == "play")
        #expect(AndroidMediaOp.pause.dispatchKeyword == "pause")
        #expect(AndroidMediaOp.next.dispatchKeyword == "next")
        #expect(AndroidMediaOp.previous.dispatchKeyword == "previous")
        #expect(AndroidMediaOp.fastForward.dispatchKeyword == "fast-forward")
        #expect(AndroidMediaOp.rewind.dispatchKeyword == "rewind")
        #expect(AndroidMediaOp.stop.dispatchKeyword == "stop")
        #expect(AndroidMediaOp.seek(positionMs: 1).dispatchKeyword == nil)
    }
}
