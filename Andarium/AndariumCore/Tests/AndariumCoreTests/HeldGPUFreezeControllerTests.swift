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

    init(_ log: Log) { self.log = log }

    func holdGuestGPU() { log.calls.append("hold") }
    func releaseGuestGPU() { log.calls.append("release") }
    func flushGuest(until deadline: DispatchTime?) { log.calls.append("flush") }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) { log.calls.append("quiesce") }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        log.calls.append("resume")
        pendingResume = finished
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) { finished() }
    func guestProcessorTime() async -> UInt64? { 5 }
}

/// The media effects, with the freezing calls recorded in the same log.
@MainActor
private final class MediaFake: MediaBackgroundEffects {
    let log: Log
    var display: Bool? = true

    init(_ log: Log) { self.log = log }

    func armGuestGPUHold(after seconds: TimeInterval) {}
    func holdGuestGPUWhenIdle(quiet: TimeInterval) { log.calls.append("hold-when-idle") }
    var guestDisplayActive: Bool? { display }
    func pressPowerKey() {
        log.calls.append("power-key")
        display = !(display ?? true)
    }
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool { display == false }
    func setPageCacheTrimming(_ enabled: Bool) { log.calls.append("trim(\(enabled))") }
    func setBackgroundThrottle(_ enabled: Bool) { log.calls.append("throttle(\(enabled))") }
    func setBackgroundBoost(_ raised: Bool) { log.calls.append("boost(\(raised))") }
    func setMicrophoneClosed(_ closed: Bool) { log.calls.append("mic(closed: \(closed))") }
    func setAudioBackground(_ mode: AudioBackground) { log.calls.append("audio(\(mode))") }
    func setMediaSessionPaused(_ paused: Bool) {}
    func stopPictureInPicture() {}
    func dispatchMedia(_ op: AndroidMediaOp, package: String) {}
    func watchHeldGPUWaiters() { log.calls.append("watch") }
    func stopWatchingHeldGPUWaiters() { log.calls.append("stop-watching") }
    func unfreezeHeldGPUWaiters() { log.calls.append("unfreeze") }
    func forgetHeldGPUWaiters() { log.calls.append("forget") }
}

/// The effects of a controller that was built before the freezing existed: it
/// takes the protocol's defaults for the three new calls.
@MainActor
private final class OldMediaFake: MediaBackgroundEffects {
    var calls = 0
    func armGuestGPUHold(after seconds: TimeInterval) { calls += 1 }
    func holdGuestGPUWhenIdle(quiet: TimeInterval) { calls += 1 }
    var guestDisplayActive: Bool? { true }
    func pressPowerKey() { calls += 1 }
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool { true }
    func setPageCacheTrimming(_ enabled: Bool) { calls += 1 }
    func setBackgroundThrottle(_ enabled: Bool) { calls += 1 }
    func setBackgroundBoost(_ raised: Bool) { calls += 1 }
    func setMicrophoneClosed(_ closed: Bool) { calls += 1 }
    func setAudioBackground(_ mode: AudioBackground) { calls += 1 }
    func setMediaSessionPaused(_ paused: Bool) { calls += 1 }
    func stopPictureInPicture() { calls += 1 }
    func dispatchMedia(_ op: AndroidMediaOp, package: String) { calls += 1 }
}

@MainActor
private final class ManualHandle: PauseTimerHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

/// Timers that run when the test moves time.
@MainActor
private final class ManualTimers: PauseTimers {
    private struct Entry {
        var due: Double
        var action: @MainActor () -> Void
        var handle: ManualHandle
    }
    var now = 1_000.0
    private var entries: [Entry] = []

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        let handle = ManualHandle()
        entries.append(Entry(due: now + seconds, action: action, handle: handle))
        return handle
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle { ManualHandle() }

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
private final class Settings {
    var mode = BackgroundMode.media
    var window = BackgroundWindowState.none
}

// MARK: The rig

@MainActor
private struct Rig {
    let controller: PauseController
    let effects: PauseFake
    let media: MediaFake
    let timers: ManualTimers
    let log: Log
    let settings: Settings
    private let scratch: ScratchDirectory

    init(mode: BackgroundMode = .media) throws {
        log = Log()
        effects = PauseFake(log)
        media = MediaFake(log)
        timers = ManualTimers()
        settings = Settings()
        settings.mode = mode
        scratch = try ScratchDirectory("andarium-held-freeze-")
        let settings = settings
        let timers = timers
        controller = PauseController(
            effects: effects, marker: PauseMarker(url: scratch.url.appendingPathComponent("pause.json")),
            runClock: GuestRunClock(), spaceWait: { _ in },
            media: MediaBackground(
                effects: media, timers: timers, mode: { settings.mode }, run: { MediaRunConditions() },
                window: { settings.window }, now: { timers.now }))
        controller.guestDidStart()
    }

    var calls: [String] { log.calls }
    func clearCalls() { log.calls.removeAll() }

    /// Android plays and its sound reaches the output.
    func play() {
        controller.mediaSessionDidChange(musicSession())
        controller.audioEvent(.outputStarted)
    }

    func leaveWhilePlaying() {
        play()
        controller.didEnterBackground()
    }

    /// The calls that are the freezing's, in order.
    var freezingCalls: [String] { calls.filter { ["watch", "stop-watching", "unfreeze", "forget"].contains($0) } }
    var touchedFreezing: Bool { !freezingCalls.isEmpty }

    func index(_ call: String) -> Int? { calls.firstIndex(of: call) }
}

// MARK: The rows

@MainActor
struct HeldGPUFreezeControllerTests {
    /// Red: no watch is asked for after the hold, or one before it.
    @Test func aHoldThatKeepsTheGuestRunningIsWatchedAfterItLands() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        #expect(rig.controller.phase == .media)
        #expect(rig.calls.filter { $0 == "watch" }.count == 1)
        let hold = try #require(rig.index("hold-when-idle"))
        #expect(try #require(rig.index("watch")) == hold + 1, "the watch did not follow the hold that waits for quiet")
        #expect(!rig.calls.contains("unfreeze"), "something was thawed before any release")
    }

    /// Red: the thaw comes after the wake key, or not right after the release.
    @Test func theReleaseThawsAtOnceBeforeTheWakeKey() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.willEnterForeground()
        let release = try #require(rig.index("release"))
        #expect(rig.index("unfreeze") == release + 1, "the thaw was not the very next thing after the release")
        let key = try #require(rig.index("power-key"))
        #expect(try #require(rig.index("unfreeze")) < key, "the wake key came before the thaw")
        #expect(rig.calls.filter { $0 == "unfreeze" }.count == 1)

        // A screen that something woke meanwhile is not pressed, and the thaw
        // still follows the release at once, not the end of the return.
        let awake = try Rig()
        awake.leaveWhilePlaying()
        awake.media.display = true
        awake.clearCalls()
        awake.controller.willEnterForeground()
        #expect(!awake.calls.contains("power-key"))
        #expect(awake.index("unfreeze") == (awake.index("release") ?? -2) + 1, "the thaw did not follow the release at once: \(awake.calls)")
    }

    /// Red: a call to the freezing in a run that never held its GPU for a
    /// guest that keeps running: the pause mode, a guest that plays nothing, the
    /// modes that are off (the mode is Pause), a guest in front.
    @Test func nothingChangesWhenNoHoldKeepsTheGuestRunning() throws {
        // The Pause mode, with media playing: hold, audio, quiesce, and back.
        let pause = try Rig(mode: .pause)
        pause.leaveWhilePlaying()
        #expect(pause.controller.phase == .paused)
        pause.controller.willEnterForeground()
        pause.effects.pendingResume?()
        pause.controller.didBecomeActive()
        #expect(!pause.touchedFreezing, "the Pause mode touched the freezing: \(pause.calls)")
        #expect(pause.calls.contains("hold") && pause.calls.contains("release"))

        // The media mode with nothing playing keeps nothing.
        let quiet = try Rig()
        quiet.controller.didEnterBackground()
        quiet.controller.willEnterForeground()
        quiet.effects.pendingResume?()
        #expect(!quiet.touchedFreezing, "a guest that plays nothing touched the freezing: \(quiet.calls)")

        // In front: the guest is written back and nothing more, and nothing
        // is held, watched or thawed.
        let front = try Rig()
        front.play()
        front.controller.willResignActive()
        front.controller.didBecomeActive()
        #expect(!front.touchedFreezing && !front.calls.contains("hold") && !front.calls.contains("release"))

        // The end of a run that never held for media forgets nothing.
        let ended = try Rig(mode: .pause)
        ended.leaveWhilePlaying()
        ended.controller.guestDidEnd()
        #expect(!ended.touchedFreezing)
    }

    /// The controllers of the application's tests that never heard of the
    /// freezing take the defaults of its calls.
    @Test func aMediaEffectsThatFreezesNothingStillWorks() throws {
        let fake = OldMediaFake()
        let scratch = try ScratchDirectory("andarium-held-freeze-old-")
        let timers = ManualTimers()
        let controller = PauseController(
            effects: PauseFake(Log()), marker: PauseMarker(url: scratch.url.appendingPathComponent("pause.json")),
            runClock: GuestRunClock(), spaceWait: { _ in },
            media: MediaBackground(
                effects: fake, timers: timers, mode: { .media }, run: { MediaRunConditions() }, now: { timers.now }))
        controller.guestDidStart()
        controller.mediaSessionDidChange(musicSession())
        controller.audioEvent(.outputStarted)
        controller.didEnterBackground()
        controller.willEnterForeground()
        controller.guestDidEnd()
        #expect(controller.phase == .foreground)
    }

    /// Red: a guest whose kernel sleeps is asked for the thaw before it is
    /// resumed, or the thaw is dropped.
    @Test func aThawWaitsForAGuestThatSleptToBeAwake() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        // The media stops and the guest is paused behind the screen.
        rig.controller.audioEvent(.outputStopped)
        rig.controller.audioEvent(.outputReleased)
        rig.timers.advance(by: 120)
        #expect(rig.controller.phase == .paused, "the guest was not paused")
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls.contains("release") && rig.calls.contains("resume"))
        #expect(!rig.calls.contains("unfreeze"), "the guest was asked while it was waking")
        let finish = try #require(rig.effects.pendingResume)
        finish()
        let thaw = try #require(rig.index("unfreeze"), "the thaw never came after the resume")
        if let key = rig.index("power-key") { #expect(thaw < key, "the wake key came before the thaw") }
        #expect(rig.calls.filter { $0 == "unfreeze" }.count == 1)
    }

    /// Red: the loop reads on after the media ended and the stay became a
    /// paused one behind the held GPU, or the book is dropped with it.
    @Test func theLoopEndsWhenTheMediaEndsAndTheStayIsPausedBehindTheHeldGPU() throws {
        let rig = try Rig()
        rig.leaveWhilePlaying()
        rig.clearCalls()
        rig.controller.audioEvent(.outputStopped)
        rig.controller.audioEvent(.outputReleased)
        rig.timers.advance(by: 120)
        #expect(rig.controller.phase == .paused, "the guest was not paused")
        #expect(rig.freezingCalls == ["stop-watching"], "the loop did not end once, and nothing else: \(rig.calls)")
        // The book is kept: the release thaws, and the loop is not ended twice.
        rig.clearCalls()
        rig.controller.willEnterForeground()
        rig.effects.pendingResume?()
        #expect(rig.freezingCalls == ["unfreeze"], "\(rig.calls)")
        // A stay that never lost its media does not end the loop before the release.
        let playing = try Rig()
        playing.leaveWhilePlaying()
        playing.controller.willEnterForeground()
        #expect(!playing.calls.contains("stop-watching"), "the loop ended with the media still kept: \(playing.calls)")
    }

    /// Red: the second release does not try again what the first could not
    /// thaw, or a watch is not begun again by the second hold.
    @Test func everyReleaseOfTheRunAsksForTheThawAgain() throws {
        let rig = try Rig()
        for _ in 0..<3 {
            rig.leaveWhilePlaying()
            rig.controller.willEnterForeground()
            rig.controller.didBecomeActive()
        }
        #expect(rig.calls.filter { $0 == "watch" }.count == 3)
        #expect(rig.calls.filter { $0 == "unfreeze" }.count == 3)
        // A return that follows a hold of a paused guest is a release too: it
        // asks again for what an earlier release could not thaw.
        rig.settings.mode = .pause
        rig.clearCalls()
        rig.leaveWhilePlaying()
        rig.controller.willEnterForeground()
        rig.effects.pendingResume?()
        #expect(!rig.calls.contains("watch"), "a hold of a paused guest was watched")
        #expect(rig.calls.filter { $0 == "unfreeze" }.count == 1)
    }

    /// Red: the set kept at the end of a run, or a thaw sent to a guest that
    /// ended.
    @Test func theEndOfTheRunAndARestartForget() throws {
        let ended = try Rig()
        ended.leaveWhilePlaying()
        ended.clearCalls()
        ended.controller.guestDidEnd()
        #expect(ended.freezingCalls == ["forget"])
        ended.controller.willEnterForeground()
        #expect(!ended.calls.contains("unfreeze"), "a thaw followed the end of the run")

        let restarted = try Rig()
        restarted.leaveWhilePlaying()
        restarted.clearCalls()
        restarted.controller.guestDidRestart()
        #expect(restarted.freezingCalls == ["forget"])
        restarted.clearCalls()
        restarted.controller.willEnterForeground()
        #expect(!restarted.calls.contains("unfreeze"), "a thaw followed the restart of the guest")
        // Forgotten once.
        restarted.controller.guestDidEnd()
        #expect(!restarted.calls.contains("forget"))
    }

    /// Red: the hold before Picture in Picture's window is not watched, or its
    /// release (the window's start) does not thaw.
    @Test func theHoldBeforeThePictureInPictureWindowIsWatchedAndReleasedAtItsStart() throws {
        let rig = try Rig(mode: .pictureInPicture)
        rig.settings.window = .possible
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .pictureInPicture)
        let hold = try #require(rig.index("hold"))
        #expect(rig.index("watch") == hold + 1)
        rig.clearCalls()
        rig.controller.windowDidStart()
        let release = try #require(rig.index("release"))
        #expect(rig.index("unfreeze") == release + 1)
    }
}
