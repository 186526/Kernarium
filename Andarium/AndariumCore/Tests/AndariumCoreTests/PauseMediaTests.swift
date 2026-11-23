// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// MARK: Fakes

/// One record of every call the controller makes on the effects, in order.
@MainActor
private final class Log {
    var calls: [String] = []
}

@MainActor
private final class PauseFake: PauseEffects {
    let log: Log
    var pendingResume: (@MainActor () -> Void)?
    var resumesAtOnce = false
    var flushDeadlines: [DispatchTime?] = []
    var quiesceDeadlines: [DispatchTime?] = []
    var readings: [UInt64?] = [5, 5]
    private var reads = 0

    init(_ log: Log) { self.log = log }

    func holdGuestGPU() { log.calls.append("hold") }
    func releaseGuestGPU() { log.calls.append("release") }
    func flushGuest(until deadline: DispatchTime?) {
        log.calls.append(deadline == nil ? "flush" : "flush-wait")
        flushDeadlines.append(deadline)
    }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) {
        log.calls.append("quiesce(\(reason),\(deadline == nil ? "nowait" : "wait"))")
        quiesceDeadlines.append(deadline)
    }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        log.calls.append("resume")
        pendingResume = finished
        if resumesAtOnce { finished() }
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) {
        log.calls.append("suspend(\(reason),resident)")
        finished()
    }
    func guestProcessorTime() async -> UInt64? {
        defer { reads += 1 }
        return readings[min(reads, readings.count - 1)]
    }
}

@MainActor
private final class MediaFake: MediaBackgroundEffects {
    let log: Log
    var display: Bool? = true
    var armed: [TimeInterval] = []
    var waitDeadlines: [DispatchTime] = []
    var onWait: (() -> Void)?

    init(_ log: Log) { self.log = log }

    func armGuestGPUHold(after seconds: TimeInterval) {
        armed.append(seconds)
        log.calls.append("arm-hold(\(seconds))")
    }
    var guestDisplayActive: Bool? { display }
    func pressPowerKey() {
        log.calls.append("power-key")
        display = !(display ?? true)
    }
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool {
        log.calls.append("wait-display-off")
        waitDeadlines.append(deadline)
        onWait?()
        return display == false
    }
    func setPageCacheTrimming(_ enabled: Bool) { log.calls.append("trim(\(enabled))") }
    func setBackgroundThrottle(_ enabled: Bool) { log.calls.append("throttle(\(enabled))") }
    func setMicrophoneClosed(_ closed: Bool) { log.calls.append(closed ? "mic(closed)" : "mic(open)") }
    func setAudioBackground(_ mode: AudioBackground) {
        log.calls.append("audio(\(["front", "paused", "media"][mode.rawValue]))")
    }
    func dispatchMedia(_ op: AndroidMediaOp) {
        log.calls.append("dispatch(\(op.dispatchKeyword ?? "seek"))")
    }
}

@MainActor
private final class ManualHandle: PauseTimerHandle {
    var cancelled = false
    var fired = false
    var onCancel: (() -> Void)?
    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        if !fired { onCancel?() }
    }
}

/// Timers that run when the test moves time, and a clock that moves with them.
@MainActor
private final class ManualTimers: PauseTimers {
    private struct Entry {
        var due: Double
        var action: @MainActor () -> Void
        var handle: ManualHandle
    }
    let log: Log
    var now = 1_000.0
    private var entries: [Entry] = []

    init(_ log: Log) { self.log = log }

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        let handle = ManualHandle()
        entries.append(Entry(due: now + seconds, action: action, handle: handle))
        return handle
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle {
        log.calls.append("task:\(name)")
        let handle = ManualHandle()
        handle.onCancel = { [log] in log.calls.append("task-end:\(name)") }
        return handle
    }

    var pending: Int { entries.filter { !$0.handle.cancelled }.count }

    func advance(by seconds: Double) {
        let target = now + seconds
        while let next = entries.filter({ !$0.handle.cancelled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            entries.removeAll { $0.handle === next.handle }
            next.handle.fired = true
            next.action()
        }
        now = target
    }
}

@MainActor
private final class Settings {
    var mode = BackgroundMode.media
    var run = MediaRunConditions()
}

// MARK: The rig

@MainActor
private struct Rig {
    let controller: PauseController
    let effects: PauseFake
    let media: MediaFake
    let timers: ManualTimers
    let marker: PauseMarker
    let log: Log
    let settings: Settings
    let clock: GuestRunClock

    init(mode: BackgroundMode = .media) throws {
        log = Log()
        effects = PauseFake(log)
        media = MediaFake(log)
        timers = ManualTimers(log)
        settings = Settings()
        settings.mode = mode
        clock = GuestRunClock()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-pause-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        marker = PauseMarker(url: directory.appendingPathComponent("pause.json"))
        let settings = settings
        let timers = timers
        controller = PauseController(
            effects: effects, marker: marker, runClock: clock, spaceWait: { _ in },
            media: MediaBackground(
                effects: media, timers: timers, mode: { settings.mode }, run: { settings.run },
                now: { timers.now }))
        controller.guestDidStart()
    }

    var calls: [String] { log.calls }
    var markerArmed: Bool { FileManager.default.fileExists(atPath: marker.url.path) }

    /// Android plays `session` and its sound reaches the output.
    func play(_ session: MediaSession = musicSession()) {
        controller.mediaSessionDidChange(session)
        controller.audioEvent(.outputStarted)
    }

    func clearCalls() { log.calls.removeAll() }

    /// The edge with media playing, as most tests begin.
    func leaveWhilePlaying() {
        play()
        controller.didEnterBackground()
    }
}

// MARK: The edge

@MainActor
struct PauseMediaEdgeTests {
    @Test func mediaThatPlaysKeepsTheGuestRunningInTheKeepRunningOrder() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        // The sink keeps the session; the hold's bound is armed before
        // anything can wait; the screen goes off, and the hold lands after it;
        // the storage is written back inside the edge's budget; then the
        // guest is throttled, its cache trimmed and its microphone closed.
        #expect(rig.calls == [
            "audio(media)", "arm-hold(1.5)", "power-key", "wait-display-off", "hold", "flush-wait",
            "trim(true)", "throttle(true)", "mic(closed)",
        ])
        #expect(rig.controller.phase == .media)
        #expect(rig.markerArmed)
        #expect(!rig.clock.isPaused)
    }

    @Test func theEdgesBudgetAndTheScreenWaitAreBounded() throws {
        let rig = try Rig()
        rig.play()
        let began = DispatchTime.now()
        rig.controller.didEnterBackground()
        let flush = try #require(rig.effects.flushDeadlines.first ?? nil)
        #expect(flush >= began + PauseController.edgeBudget)
        #expect(flush <= began + PauseController.edgeBudget + .milliseconds(150))
        // The screen gets 1.5 s at most, the same bound the hold has.
        let wait = try #require(rig.media.waitDeadlines.first)
        #expect(wait >= began + .milliseconds(1_500))
        #expect(wait <= began + .milliseconds(1_650))
        #expect(rig.media.armed == [1.5])
    }

    @Test func aScreenThatIsOffAlreadyIsLeftAlone() throws {
        let rig = try Rig()
        rig.media.display = false
        rig.leaveWhilePlaying()
        #expect(rig.calls == [
            "audio(media)", "arm-hold(1.5)", "hold", "flush-wait", "trim(true)", "throttle(true)", "mic(closed)",
        ])
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(!rig.calls.contains("power-key"))
    }

    @Test func aDisplayThatCannotBeReadIsTurnedOff() throws {
        let rig = try Rig()
        rig.media.display = nil
        rig.leaveWhilePlaying()
        #expect(rig.calls.contains("power-key"))
    }

    @Test func theHoldIsTakenWhetherOrNotTheScreenWentOff() throws {
        let rig = try Rig()
        rig.media.onWait = { rig.media.display = true }
        rig.leaveWhilePlaying()
        let order = rig.calls
        #expect(order.firstIndex(of: "wait-display-off")! < order.firstIndex(of: "hold")!)
        #expect(order.firstIndex(of: "hold")! < order.firstIndex(of: "flush-wait")!)
        #expect(rig.controller.phase == .media)
    }

    @Test func noGuestNoEdge() throws {
        let rig = try Rig()
        rig.controller.guestDidEnd()
        rig.clearCalls()
        rig.controller.didEnterBackground()
        #expect(rig.calls.isEmpty)
    }

    @Test func aSecondEdgeIsIgnored() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.didEnterBackground()
        #expect(rig.calls.isEmpty)
    }

    // MARK: What does not keep the guest

    private func pauses(_ prepare: (Rig) -> Void) throws -> [String] {
        let rig = try Rig()
        prepare(rig)
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .paused)
        return rig.calls
    }

    private let plainPause = ["hold", "audio(paused)", "quiesce(background,wait)"]

    @Test func thePauseModePausesWhateverPlays() throws {
        let rig = try Rig(mode: .pause)
        rig.play()
        rig.controller.didEnterBackground()
        #expect(rig.calls == plainPause)
    }

    @Test func theModesNotBuiltYetPauseToo() throws {
        for mode in [BackgroundMode.pictureInPicture, .keepRunning] {
            let rig = try Rig(mode: mode)
            rig.play()
            rig.controller.didEnterBackground()
            #expect(rig.calls == plainPause)
        }
    }

    @Test func aGameWithNoSessionPauses() throws {
        #expect(try pauses { $0.controller.audioEvent(.outputStarted) } == plainPause)
    }

    @Test func aCallPauses() throws {
        #expect(try pauses { $0.play(musicSession(usage: 2)) } == plainPause)
    }

    @Test func castingPauses() throws {
        #expect(try pauses { $0.play(musicSession(playbackType: 2)) } == plainPause)
    }

    /// A session that says it plays with no sound, or with sixty seconds of
    /// silence, has been seen playing: it pauses as media does that stopped,
    /// with its card.
    private let cardPause = [
        "arm-hold(1.5)", "power-key", "wait-display-off", "hold", "audio(paused)", "quiesce(background,wait)",
    ]

    @Test func aSessionStuckPlayingWithNoSoundPausesWithItsCard() throws {
        #expect(try pauses { $0.controller.mediaSessionDidChange(musicSession()) } == cardPause)
    }

    @Test func aStreamSilentForSixtySecondsPausesWithItsCard() throws {
        #expect(try pauses { $0.play(); $0.controller.audioEvent(.silence) } == cardPause)
    }

    @Test func aRunThatIsNotNormalPauses() throws {
        #expect(try pauses { $0.play(); $0.settings.run = MediaRunConditions(normalRun: false) } == plainPause)
        #expect(try pauses { $0.play(); $0.settings.run = MediaRunConditions(booted: false) } == plainPause)
        #expect(try pauses { $0.play(); $0.settings.run = MediaRunConditions(stopping: true) } == plainPause)
        #expect(try pauses { $0.play(); $0.settings.run = MediaRunConditions(shuttingDown: true) } == plainPause)
    }

    @Test func aStreamThatStoppedLongAgoPausesButOneThatStoppedJustNowDoesNot() throws {
        let stale = try Rig()
        stale.play()
        stale.controller.audioEvent(.outputStopped)
        stale.timers.now += 3.5
        stale.controller.didEnterBackground()
        #expect(stale.controller.phase == .paused)
        let fresh = try Rig()
        fresh.play()
        fresh.controller.audioEvent(.outputStopped)
        fresh.timers.now += 2.5
        fresh.controller.didEnterBackground()
        #expect(fresh.controller.phase == .media)
    }

    @Test func aGuestPausedForSpaceKeepsNoMedia() async throws {
        let rig = try Rig()
        rig.play()
        #expect(rig.controller.beginSpacePause())
        rig.clearCalls()
        rig.controller.didEnterBackground()
        #expect(rig.calls == ["hold", "audio(paused)"])
        #expect(rig.controller.phase == .paused)
    }

    // MARK: Media that was paused at the edge

    @Test func pausedMediaWithACardPausesAfterTurningTheScreenOff() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.controller.audioEvent(.outputReleased)
        rig.timers.now += 60
        rig.clearCalls()
        rig.controller.didEnterBackground()
        #expect(rig.calls == [
            "arm-hold(1.5)", "power-key", "wait-display-off", "hold", "audio(paused)", "quiesce(background,wait)",
        ])
        #expect(rig.controller.phase == .paused)
        #expect(rig.markerArmed)
        #expect(rig.clock.isPaused)
    }

    @Test func aCardOlderThanTenMinutesIsPlainPause() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.controller.audioEvent(.outputReleased)
        rig.timers.now += 601
        rig.clearCalls()
        rig.controller.didEnterBackground()
        #expect(rig.calls == plainPause)
    }

    @Test func aPausedSessionThatNeverPlayedHasNoCardToKeep() throws {
        let rig = try Rig()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.controller.didEnterBackground()
        #expect(rig.calls == plainPause)
    }

    // MARK: The return

    @Test func theReturnFromKeptMediaRestoresWhatTheEdgeChanged() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.willEnterForeground()
        // Full speed first; the output plays as before; the hold goes; the
        // screen, which needs the GPU and a running guest, comes last, and
        // the microphone with it. No resume: the guest never paused.
        #expect(rig.calls == ["throttle(false)", "trim(false)", "audio(front)", "release", "power-key", "mic(open)"])
        #expect(rig.controller.phase == .foreground)
        #expect(!rig.markerArmed)
        #expect(rig.controller.guestIsAwake)
    }

    @Test func theReturnAfterTheMediaEndedResumesTheGuestThenRestores() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 11)
        #expect(rig.controller.phase == .paused)
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls == ["audio(front)", "release", "resume"])
        #expect(rig.markerArmed)
        rig.effects.pendingResume?()
        #expect(rig.calls == ["audio(front)", "release", "resume", "power-key", "mic(open)"])
        #expect(!rig.markerArmed)
        #expect(!rig.clock.isPaused)
    }

    @Test func thePauseModeReturnSetsTheOutputBackToFront() throws {
        let rig = try Rig(mode: .pause)
        rig.controller.didEnterBackground()
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls == ["audio(front)", "release", "resume"])
    }

    @Test func aControllerWithNoMediaIsAsItWas() throws {
        let log = Log()
        let effects = PauseFake(log)
        let marker = PauseMarker(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-no-media-\(UUID().uuidString)/pause.json"))
        let controller = PauseController(effects: effects, marker: marker, spaceWait: { _ in })
        controller.guestDidStart()
        controller.mediaSessionDidChange(musicSession())
        controller.audioEvent(.outputStarted)
        controller.audioEvent(.interruptionBegan)
        controller.remoteCommand(.play)
        controller.didEnterBackground()
        #expect(log.calls == ["hold", "quiesce(background,wait)"])
        #expect(controller.mediaState == MediaState())
        #expect(controller.phase == .paused)
        controller.willEnterForeground()
        #expect(log.calls == ["hold", "quiesce(background,wait)", "release", "resume"])
    }
}

// MARK: Behind the edge

@MainActor
struct PauseMediaGraceTests {
    @Test func theGuestPausesTenSecondsAfterTheMediaStops() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        #expect(rig.calls == ["task:media-grace"])
        rig.timers.advance(by: 9.9)
        #expect(rig.controller.phase == .media)
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })
        rig.timers.advance(by: 0.2)
        // Full speed first, so that the quiesce is not throttled; the sink
        // lets go of the session; the storage is written back with the whole
        // budget; the assertion ends after it.
        #expect(rig.calls == [
            "task:media-grace", "throttle(false)", "trim(false)", "audio(paused)", "quiesce(media ended,wait)",
            "task-end:media-grace",
        ])
        #expect(rig.controller.phase == .paused)
        #expect(rig.clock.isPaused)
        #expect(rig.markerArmed)
        #expect(rig.timers.pending == 0)
    }

    @Test func theQuiesceGetsTheWholeBudgetFromItsOwnStart() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        let began = DispatchTime.now()
        rig.timers.advance(by: 11)
        let deadline = try #require(rig.effects.quiesceDeadlines.last ?? nil)
        #expect(deadline >= began + PauseController.edgeBudget)
        #expect(deadline <= began + PauseController.edgeBudget + .milliseconds(150))
    }

    @Test func bufferingAndConnectingGetTwentyFiveSeconds() throws {
        for waiting in [AndroidPlayback.buffering, AndroidPlayback.connecting] {
            let rig = try Rig()
            rig.leaveWhilePlaying()
            rig.controller.mediaSessionDidChange(musicSession(state: waiting))
            rig.controller.audioEvent(.outputReleased)
            rig.timers.advance(by: 24.9)
            #expect(rig.controller.phase == .media, "\(waiting)")
            rig.timers.advance(by: 0.2)
            #expect(rig.controller.phase == .paused, "\(waiting)")
        }
    }

    @Test func mediaThatPlaysAgainEndsTheGrace() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 6)
        rig.clearCalls()
        rig.controller.mediaSessionDidChange(musicSession(state: 3))
        #expect(rig.calls == ["task-end:media-grace"])
        rig.timers.advance(by: 60)
        #expect(rig.controller.phase == .media)
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })
    }

    @Test func repeatedLooksDoNotMoveTheEndOfTheGrace() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 5)
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.controller.audioEvent(.outputReleased)
        rig.timers.advance(by: 4.9)
        #expect(rig.controller.phase == .media)
        rig.timers.advance(by: 0.2)
        #expect(rig.controller.phase == .paused)
        #expect(rig.calls.filter { $0 == "task:media-grace" }.count == 1)
    }

    @Test func aReleasedOutputStartsTheGrace() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.outputReleased)
        #expect(rig.calls == ["task:media-grace"])
        rig.timers.advance(by: 10.1)
        #expect(rig.controller.phase == .paused)
    }

    @Test func aStoppedStreamHasThreeSecondsBeforeTheGraceStarts() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.outputStopped)
        rig.timers.advance(by: 2.9)
        #expect(rig.calls.isEmpty)
        rig.timers.advance(by: 0.3)
        #expect(rig.calls == ["task:media-grace"])
        // The guest pauses about thirteen seconds after the sound stopped.
        rig.timers.advance(by: 9.7)
        #expect(rig.controller.phase == .media)
        rig.timers.advance(by: 0.3)
        #expect(rig.controller.phase == .paused)
    }

    @Test func aStreamThatStartsAgainInTheWindowCancelsTheLook() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.audioEvent(.outputStopped)
        rig.timers.advance(by: 1)
        rig.controller.audioEvent(.outputStarted)
        rig.timers.advance(by: 60)
        #expect(rig.controller.phase == .media)
        #expect(!rig.calls.contains("task:media-grace"))
    }

    @Test func sixtySecondsOfSilenceStartTheGraceAndSoundEndsIt() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.silence)
        #expect(rig.calls == ["task:media-grace"])
        rig.timers.advance(by: 5)
        rig.controller.audioEvent(.outputStarted)
        #expect(rig.calls == ["task:media-grace", "task-end:media-grace"])
        rig.timers.advance(by: 60)
        #expect(rig.controller.phase == .media)
    }

    @Test func theSoundWindowMayEndWhileTheEdgeWaitsForTheScreen() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.audioEvent(.outputStopped)
        rig.timers.now += 2
        // The wait for the screen takes the rest of the window.
        rig.media.onWait = { rig.timers.now += 2 }
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .media)
        #expect(rig.calls.last == "task:media-grace")
    }

    @Test func aRunThatStopsBehindTheEdgeStartsTheGrace() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.settings.run = MediaRunConditions(shuttingDown: true)
        rig.controller.mediaSessionDidChange(musicSession())
        #expect(rig.calls == ["task:media-grace"])
    }

    @Test func theVerdictIsAvailableToTheApplication() throws {
        let rig = try Rig()
        #expect(rig.controller.mediaVerdict == .refuse(.noSession))
        rig.play()
        #expect(rig.controller.mediaVerdict == .keep)
        rig.controller.audioEvent(.silence)
        #expect(rig.controller.mediaVerdict == .refuse(.silent))
    }

    @Test func theGuestCanBeAskedInTheForegroundAndWhileKept() throws {
        let rig = try Rig()
        #expect(rig.controller.guestCanBeAsked && rig.controller.guestIsAwake)
        rig.leaveWhilePlaying()
        #expect(rig.controller.guestCanBeAsked)
        #expect(!rig.controller.guestIsAwake)
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 11)
        #expect(!rig.controller.guestCanBeAsked)
    }

    // MARK: Interruptions and routes

    @Test func anInterruptionInTheForegroundPausesAndItsEndPlaysAgain() throws {
        let rig = try Rig()
        rig.play()
        rig.clearCalls()
        rig.controller.audioEvent(.interruptionBegan)
        #expect(rig.calls == ["dispatch(pause)"])
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls == ["dispatch(pause)", "dispatch(play)"])
    }

    @Test func anInterruptionThatShouldNotResumeDoesNot() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.audioEvent(.interruptionBegan)
        rig.clearCalls()
        rig.controller.audioEvent(.interruptionEnded(shouldResume: false))
        #expect(rig.calls.isEmpty)
        // And the end that follows is nobody's to answer.
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls.isEmpty)
    }

    @Test func anInterruptionOfNothingThatPlaysChangesNothing() throws {
        let rig = try Rig()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.controller.audioEvent(.interruptionBegan)
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls.isEmpty)
        let game = try Rig()
        game.play(musicSession(usage: 14))
        game.controller.audioEvent(.interruptionBegan)
        #expect(game.calls.isEmpty)
    }

    @Test func anInterruptionBehindTheEdgePausesTheGuestAtOnceUnderAnAssertion() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.interruptionBegan)
        #expect(rig.calls == [
            "dispatch(pause)", "task:media-interruption", "throttle(false)", "trim(false)", "audio(paused)",
            "quiesce(interruption,wait)", "task-end:media-interruption",
        ])
        #expect(rig.controller.phase == .paused)
        #expect(rig.timers.pending == 0)
    }

    @Test func itsEndWakesTheGuestFirstThenPlays() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.audioEvent(.interruptionBegan)
        rig.clearCalls()
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls == ["task:media-remote", "audio(media)", "resume"])
        rig.effects.pendingResume?()
        #expect(rig.calls.last == "dispatch(play)")
        rig.controller.audioEvent(.outputStarted)
        #expect(rig.controller.phase == .media)
    }

    @Test func anInterruptionThatEndsInThePauseModeWakesNothing() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.audioEvent(.interruptionBegan)
        rig.settings.mode = .pause
        rig.controller.didEnterBackground()
        rig.clearCalls()
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls.isEmpty)
    }

    @Test func aRouteLostPausesWhileAnythingPlays() throws {
        let rig = try Rig()
        rig.play()
        rig.clearCalls()
        rig.controller.audioEvent(.routeLost)
        #expect(rig.calls == ["dispatch(pause)"])
        // Not an interruption: nothing plays again by itself.
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls == ["dispatch(pause)"])
    }

    @Test func aRouteLostBehindTheEdgePausesAndTheGraceFollows() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.routeLost)
        #expect(rig.calls == ["dispatch(pause)"])
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 10.1)
        #expect(rig.controller.phase == .paused)
    }

    @Test func aRouteLostWhileNothingPlaysSaysNothing() throws {
        let rig = try Rig()
        rig.controller.audioEvent(.routeLost)
        #expect(rig.calls.isEmpty)
    }
}

// MARK: Remote commands

@MainActor
struct PauseMediaRemoteTests {
    /// The guest paused at the edge with a card kept: the sound stopped, the
    /// session says paused, and the app is out of the foreground.
    private func pausedBehindTheEdge(_ rig: Rig) {
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 11)
        rig.clearCalls()
    }

    @Test func aCommandInTheForegroundGoesStraightToTheSession() throws {
        let rig = try Rig()
        rig.play()
        rig.clearCalls()
        rig.controller.remoteCommand(.togglePlayPause)
        rig.controller.remoteCommand(.nextTrack)
        #expect(rig.calls == ["dispatch(pause)", "dispatch(next)"])
    }

    @Test func aCommandWhileKeptGoesStraightToTheSession() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.remoteCommand(.previousTrack)
        #expect(rig.calls == ["dispatch(previous)"])
    }

    @Test func aCommandTheSessionDoesNotOfferGoesNowhere() throws {
        let rig = try Rig()
        rig.play(musicSession(actions: [.play, .pause]))
        rig.clearCalls()
        rig.controller.remoteCommand(.nextTrack)
        rig.controller.remoteCommand(.stop)
        rig.controller.remoteCommand(.changePlaybackPosition(seconds: 4))
        #expect(rig.calls.isEmpty)
    }

    @Test func thePauseModeAnswersNoCommand() throws {
        let rig = try Rig(mode: .pause)
        rig.play()
        rig.clearCalls()
        rig.controller.remoteCommand(.pause)
        #expect(rig.calls.isEmpty)
    }

    @Test func aPlayWakesThePausedGuestAndWaitsForTheOutput() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.play)
        // The assertion first; the sink claims the session before the guest
        // wakes; the microphone is closed, as behind any edge.
        #expect(rig.calls == ["task:media-remote", "audio(media)", "resume"])
        #expect(rig.controller.phase == .paused)
        #expect(!rig.controller.guestCanBeAsked)
        rig.effects.pendingResume?()
        #expect(rig.calls.last == "dispatch(play)")
        #expect(!rig.clock.isPaused)
        rig.clearCalls()
        rig.controller.audioEvent(.outputStarted)
        // The audio mode keeps the application running: the guest is kept as
        // at the edge, and its grace waits on the session read.
        #expect(rig.calls == ["task-end:media-remote", "trim(true)", "throttle(true)", "task:media-grace"])
        #expect(rig.controller.phase == .media)
        rig.controller.mediaSessionDidChange(musicSession())
        #expect(rig.calls.last == "task-end:media-grace")
        rig.timers.advance(by: 60)
        #expect(rig.controller.phase == .media)
    }

    @Test func aPlayThatNeverStartsPausesTheGuestAgainAfterEightSeconds() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.play)
        rig.effects.pendingResume?()
        rig.clearCalls()
        rig.timers.advance(by: 7.9)
        #expect(rig.calls.isEmpty)
        rig.timers.advance(by: 0.2)
        #expect(rig.calls == ["task-end:media-remote", "audio(paused)", "quiesce(media did not start,wait)"])
        #expect(rig.controller.phase == .paused)
        #expect(rig.clock.isPaused)
        #expect(rig.timers.pending == 0)
    }

    @Test func aPauseOrStopToAPausedGuestIsAlreadyDone() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.pause)
        rig.controller.remoteCommand(.stop)
        #expect(rig.calls.isEmpty)
    }

    @Test func otherCommandsWakeThePausedGuestToo() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.nextTrack)
        #expect(rig.calls == ["task:media-remote", "audio(media)", "resume"])
        rig.effects.pendingResume?()
        #expect(rig.calls.last == "dispatch(next)")
    }

    @Test func commandsThatArriveWhileTheGuestWakesWaitInOrderAndAreBounded() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.play)
        rig.controller.remoteCommand(.nextTrack)
        rig.controller.remoteCommand(.previousTrack)
        for _ in 0..<20 { rig.controller.remoteCommand(.nextTrack) }
        rig.effects.pendingResume?()
        let dispatched = rig.calls.filter { $0.hasPrefix("dispatch") }
        #expect(Array(dispatched.prefix(3)) == ["dispatch(play)", "dispatch(next)", "dispatch(previous)"])
        #expect(dispatched.count == 4)
        // Once the guest is back a command goes straight on.
        rig.clearCalls()
        rig.controller.remoteCommand(.togglePlayPause)
        #expect(rig.calls == ["dispatch(play)"])
    }

    @Test func aGuestWokenTwiceAtOnceResumesOnce() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.play)
        rig.controller.remoteCommand(.play)
        #expect(rig.calls.filter { $0 == "resume" }.count == 1)
    }

    @Test func noCardNoWake() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.timers.now += 601
        rig.controller.remoteCommand(.play)
        #expect(rig.calls.isEmpty)
    }

    @Test func aGuestPausedForPlainPauseWithNoMediaIsNotWoken() throws {
        let rig = try Rig(mode: .pause)
        rig.play()
        rig.controller.didEnterBackground()
        rig.clearCalls()
        rig.controller.remoteCommand(.play)
        #expect(rig.calls.isEmpty)
    }

    @Test func aGuestPausedForSpaceIsNeverWokenByACommand() async throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        #expect(rig.controller.beginSpacePause())
        _ = await rig.controller.settleSpacePause()
        rig.clearCalls()
        rig.controller.remoteCommand(.play)
        rig.controller.audioEvent(.interruptionEnded(shouldResume: true))
        #expect(rig.calls.isEmpty)
    }

    @Test func theReturnWhileTheGuestWakesDropsTheCommandsAndRestoresAfterIt() throws {
        let rig = try Rig()
        pausedBehindTheEdge(rig)
        rig.controller.remoteCommand(.play)
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls == ["task-end:media-remote", "audio(front)", "release"])
        rig.effects.pendingResume?()
        #expect(!rig.calls.contains("dispatch(play)"))
        #expect(rig.calls.suffix(2) == ["power-key", "mic(open)"])
        #expect(rig.controller.phase == .foreground)
        rig.timers.advance(by: 30)
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })
    }
}

// MARK: The other lifecycle paths

@MainActor
struct PauseMediaLifecycleTests {
    @Test func aSpacePauseBehindTheEdgeEndsTheMediaPhaseAndKeepsTheHold() async throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.clearCalls()
        #expect(rig.controller.beginSpacePause())
        #expect(rig.calls == ["task-end:media-grace", "throttle(false)", "trim(false)", "audio(paused)"])
        #expect(rig.controller.phase == .paused)
        #expect(rig.clock.isPaused)
        let outcome = await rig.controller.settleSpacePause()
        #expect(outcome == .held)
        #expect(rig.calls.contains("suspend(low space,resident)"))
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })
        rig.timers.advance(by: 60)
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })

        // The return leaves it paused, and the person's resume brings the
        // screen and the microphone back.
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls == ["audio(front)", "release"])
        rig.effects.resumesAtOnce = true
        let began = rig.controller.resumeFromSpacePause(finished: {})
        #expect(began)
        #expect(rig.calls == ["audio(front)", "release", "resume", "power-key", "mic(open)"])
    }

    @Test func aSpacePauseBeginsOnlyWhereTheGuestRuns() async throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.timers.advance(by: 11)
        #expect(rig.controller.phase == .paused)
        #expect(!rig.controller.beginSpacePause())
    }

    @Test func terminationBehindTheEdgeWritesBackUnthrottled() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.willTerminate()
        #expect(rig.calls == ["throttle(false)", "trim(false)", "quiesce(terminating,wait)"])
        #expect(!rig.markerArmed)
    }

    @Test func theRunEndingBehindTheEdgeCancelsEverythingAndForgetsTheMedia() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.mediaSessionDidChange(musicSession(state: 2))
        rig.clearCalls()
        rig.controller.guestDidEnd()
        #expect(rig.calls == ["task-end:media-grace", "throttle(false)", "trim(false)"])
        #expect(rig.controller.mediaState == MediaState())
        #expect(rig.controller.phase == .paused)
        rig.timers.advance(by: 60)
        #expect(!rig.calls.contains { $0.hasPrefix("quiesce") })
        #expect(rig.timers.pending == 0)
    }

    @Test func aGuestThatRestartsBehindTheEdgeIsThrottledAndTrimmedAgain() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.guestDidRestart()
        #expect(rig.calls == ["trim(true)", "throttle(true)", "mic(closed)"])
        let front = try Rig()
        front.controller.guestDidRestart()
        #expect(front.calls.isEmpty)
    }

    @Test func aQuickReturnAndLeaveAgainStartsTheMediaPhaseAgain() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.controller.willEnterForeground()
        rig.clearCalls()
        rig.controller.didEnterBackground()
        // The screen was turned on again at the return, so it goes off again.
        #expect(rig.calls == [
            "audio(media)", "arm-hold(1.5)", "power-key", "wait-display-off", "hold", "flush-wait",
            "trim(true)", "throttle(true)", "mic(closed)",
        ])
    }

    @Test func losingFocusStillOnlyFlushes() throws {
        let rig = try Rig()
        rig.play()
        rig.controller.willResignActive()
        #expect(rig.calls == ["flush"])
    }
}
