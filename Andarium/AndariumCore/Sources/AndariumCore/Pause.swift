// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// A file that outlives the process and says Andarium was out of the
/// foreground, with a guest paused, when it ended.
///
/// iOS can end a suspended application without running any of its code, and
/// the guest it hosted is then gone: the next launch boots it again. The
/// application cannot observe that ending, so it records the edge it can
/// observe: written as the guest pauses, removed once the application is back
/// in the foreground and the guest runs again, or when it will terminate on
/// its own account. A marker found at launch therefore means the previous
/// process ended while paused.
public struct PauseMarker: Sendable {
    struct Record: Codable, Equatable {
        var pausedAt: Date
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Records that the guest paused at `date`. Returns whether the marker
    /// reached storage.
    @discardableResult
    public func arm(at date: Date = Date()) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(Record(pausedAt: date)).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public func disarm() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Whether a previous process left the marker, removed so that it is
    /// reported once. A file that cannot be read still counts.
    public func consume() -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        disarm()
        return true
    }
}

/// What pausing the guest does to the runtime, behind one seam so the policy
/// is tested without it. The runtime calls run on a serial queue the
/// application owns, in the order asked.
@MainActor
public protocol PauseEffects: SpacePauseEffects {
    /// Holds every guest GPU request: iOS revokes the host GPU a few seconds
    /// after the application leaves the foreground, and a request that
    /// reaches it then makes the guest's Vulkan device lost for good. A camera
    /// video the guest runs ends first, and the call waits (bounded) until the
    /// guest has stopped it, so what it takes counts against the edge's
    /// budget.
    func holdGuestGPU()
    func releaseGuestGPU()
    /// Writes the guest's storage back and leaves it running. Waits for the
    /// write-back until `deadline`, or not at all when it is nil.
    func flushGuest(until deadline: DispatchTime?)
    /// Writes the guest's storage back and suspends it.
    func quiesceGuest(reason: String, until deadline: DispatchTime?)
}

/// Decides what happens to the guest at each lifecycle edge. A guest runs in
/// the foreground only, except in the media mode (`BackgroundMode.media`)
/// while Android's own media plays (`MediaRule`): then it keeps running with
/// its screen off, and pauses when the media stops. The other background
/// modes pause the guest here until they exist. The edge holds the GPU first
/// and releases it only once the guest is running again, which keeps the GPU
/// safe. The edge's budget starts with the edge: the hold is part of it, and
/// the write-back gets what the hold leaves.
///
/// A guest can also be paused in the foreground, for want of space on the
/// device (`RunSpace`). It stays paused until the person resumes it: a
/// lifecycle edge never wakes it, and none writes its storage again, because
/// writing it back would end the suspension.
@MainActor
public final class PauseController {
    public enum Phase: Equatable, Sendable {
        case foreground
        /// Out of the foreground with the guest paused.
        case paused
        /// Out of the foreground with the guest running behind its screen,
        /// kept for Android's media (`MediaBackground`). It ends in `.paused`
        /// when the media stops, and in `.foreground` at the return.
        case media
    }

    /// What an edge's own work may take: the watchdog answers to the edge
    /// handler as a whole.
    public nonisolated static let edgeBudget = DispatchTimeInterval.seconds(4)

    public private(set) var phase = Phase.foreground
    public var isPausedForSpace: Bool { space.isPaused }
    /// The guest can be asked something: the application is in the
    /// foreground and no resume is still under way. Opening a connection to a
    /// guest that is being resumed races a frozen kernel.
    public var guestIsAwake: Bool { phase == .foreground && resumesInFlight == 0 && !guestPaused }
    /// The guest can be asked something over the adb connection: it is awake,
    /// or it runs behind its screen for media and no resume is under way. The
    /// media channel asks it for the media session while the media plays.
    public var guestCanBeAsked: Bool {
        (phase == .foreground || phase == .media) && guestReachable
    }
    /// A guest is running, is not paused, is not being resumed and the
    /// application is not exiting.
    private var guestReachable: Bool {
        guestRunning && !terminating && resumesInFlight == 0 && !guestPaused
    }
    private let effects: any PauseEffects
    private let marker: PauseMarker
    /// Stops while the guest is paused, so timers on the guest's running time
    /// (the adb operations') do not run out meanwhile.
    private let runClock: GuestRunClock?
    private var guestRunning = false
    /// The application will exit: nothing more is sent to the guest.
    private var terminating = false
    private var gpuHeld = false
    private var guestPaused = false
    /// The guest paused for want of space, which only the person ends.
    private let space: SpacePauser
    private var inForeground = true
    /// Resumes that have started and not returned.
    private var resumesInFlight = 0
    /// How the media phase reads and acts, or nil where the application keeps
    /// no media (every edge then pauses the guest, as before the phase).
    private let media: MediaBackground?
    /// What the host knows of Android's media, updated by `mediaSessionDidChange`
    /// and `audioEvent`.
    public private(set) var mediaState = MediaState()
    private var mediaPhase = MediaPhaseState()

    /// `spaceWait` is how the confirmation of a pause for space waits between
    /// its readings (`SpacePauser`): real time unless a test says otherwise.
    public init(
        effects: any PauseEffects, marker: PauseMarker, runClock: GuestRunClock? = nil,
        spaceWait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        media: MediaBackground? = nil
    ) {
        self.effects = effects
        self.marker = marker
        self.runClock = runClock
        self.media = media
        space = SpacePauser(effects: effects, wait: spaceWait)
    }

    /// The runtime is running a guest. A guest not yet running when the
    /// application leaves the foreground is not paused, because nothing of it
    /// exists to pause; the runtime itself is only started in the foreground.
    public func guestDidStart() {
        guestRunning = true
        terminating = false
        mediaPhase.runGeneration += 1
    }

    public func guestDidEnd() {
        guestRunning = false
        endMediaRun()
        // The pause went with the guest: nothing is left to resume.
        if space.isPaused {
            space.end()
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
        }
    }

    /// Focus is lost but the process runs on: storage is written back and
    /// the guest keeps running, because stalling a user about to come straight
    /// back helps nothing.
    public func willResignActive() {
        guard guestRunning, phase == .foreground, !guestPaused else { return }
        effects.flushGuest(until: nil)
    }

    public func didEnterBackground() {
        inForeground = false
        // A Play that an interruption's end left waiting for the guest's resume
        // belongs to that foreground: it does not outlive the edge.
        if mediaPhase.recovery?.ended == true { mediaPhase.recovery = nil }
        guard guestRunning, phase == .foreground else { return }
        let deadline = DispatchTime.now() + Self.edgeBudget
        if let media, !space.isPaused, let stay = mediaStay(media) {
            enterBackgroundForMedia(media, stay: stay, until: deadline)
            marker.arm()
            return
        }
        effects.holdGuestGPU()
        gpuHeld = true
        // The sink plays nothing and releases the audio session, so iOS
        // suspends the application even if the quiesce below fails.
        setAudioBackground(.paused)
        // A guest already paused for space has written everything back and
        // is suspended, and stays resident, because the image a hibernation
        // would write is what the device is short of: only the application's
        // own state needs saying.
        if !space.isPaused { suspendForBackground(until: deadline) }
        phase = .paused
        marker.arm()
    }

    private func suspendForBackground(until deadline: DispatchTime?) {
        effects.quiesceGuest(reason: "background", until: deadline)
        guestPaused = true
        runClock?.pause()
    }

    /// Returns to the foreground. The marker stays while the resume is under
    /// way: a guest whose hibernated RAM cannot be restored ends the process
    /// inside it, and the next launch should still say the guest restarted.
    public func willEnterForeground() {
        inForeground = true
        endMediaBackground()
        if gpuHeld {
            effects.releaseGuestGPU()
            gpuHeld = false
        }
        if guestPaused, !space.isPaused {
            guestPaused = false
            resumesInFlight += 1
            effects.resumeGuest { [weak self] in
                self?.resumeFinished()
                // The screen and the microphone need a running guest.
                self?.restoreAfterMedia()
            }
        } else if resumesInFlight == 0 {
            restoreAfterMedia()
        }
        phase = .foreground
        disarmWhenSettled()
    }

    /// The device is nearly out of space: the guest counts as paused for
    /// space from now, so no lifecycle edge touches it, and
    /// `settleSpacePause` suspends it. Returns whether it began: not for a
    /// guest that is not running, is already paused, or whose application is
    /// out of the foreground with the guest paused. A guest kept running for
    /// media stops being kept: the pause ends the media phase, the GPU hold
    /// stays, and `settleSpacePause` suspends it.
    @discardableResult
    public func beginSpacePause() -> Bool {
        guard guestRunning, phase == .foreground || phase == .media, !guestPaused else { return false }
        if phase == .media {
            endMediaRunning()
            setAudioBackground(.paused)
            phase = .paused
        }
        space.begin()
        guestPaused = true
        runClock?.pause()
        return true
    }

    /// Suspends the guest of a begun pause and confirms it (`SpacePauser`),
    /// without holding the GPU, because a suspended guest makes no request and
    /// the foreground's GPU is valid.
    ///
    /// Returns `.held` once the guest holds still. A guest that still runs
    /// after the last attempt is left running and no longer counts as paused,
    /// so that the next edge treats it as any running guest, and this returns
    /// `.running`. Returns nil when the pause was ended meanwhile: the guest's
    /// run ended, or the person resumed it.
    public func settleSpacePause() async -> SpaceSuspension? {
        guard let outcome = await space.settle() else { return nil }
        if outcome == .running {
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
            // The application left meanwhile, with the guest running: the edge
            // that would have suspended it did not, for a guest paused for
            // space. In front, the screen and the microphone a media phase
            // took come back.
            if !inForeground {
                suspendForBackground(until: nil)
            } else {
                restoreAfterMedia()
            }
        }
        return outcome
    }

    /// The person resumes a guest paused for space. `finished` runs on the
    /// main actor once the guest is back. Returns whether a resume began: not
    /// when no pause is held or the application is out of the foreground,
    /// and `finished` does not run then. The marker needs no change, because
    /// only a background edge arms it and a foreground resume follows none.
    @discardableResult
    public func resumeFromSpacePause(finished: @escaping @MainActor () -> Void) -> Bool {
        guard space.isPaused, inForeground else { return false }
        guestPaused = false
        resumesInFlight += 1
        return space.resume { [weak self] in
            self?.resumeFinished()
            self?.restoreAfterMedia()
            finished()
        }
    }

    /// The application will exit: the marker goes, since the next launch is
    /// the user's own, and the guest's storage is written back with the
    /// whole of the edge budget.
    public func willTerminate() {
        marker.disarm()
        terminating = true
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        guard guestRunning, !guestPaused else { return }
        // The quiesce is not throttled.
        endMediaRunning()
        effects.quiesceGuest(reason: "terminating", until: DispatchTime.now() + Self.edgeBudget)
        guestPaused = true
        runClock?.pause()
    }

    private func resumeFinished() {
        resumesInFlight = max(resumesInFlight - 1, 0)
        if !guestPaused, resumesInFlight == 0 { runClock?.resume() }
        disarmWhenSettled()
        playAfterInterruptionOnceAwake()
    }

    private func disarmWhenSettled() {
        if inForeground, resumesInFlight == 0 { marker.disarm() }
    }
}

// MARK: - The media phase

/// How a guest stays behind the edge when its application leaves in the
/// media mode.
private enum MediaStay {
    /// Android's media plays: the guest keeps running with its screen off.
    case running
    /// Its session paused or went silent, and its card stays: the guest
    /// pauses, with its screen off first, so that a Play on the Lock Screen
    /// resumes a guest that draws nothing.
    case card
}

extension PauseController {
    /// The bound on the GPU hold at the edge: iOS first denies the GPU 2.7 s
    /// after the edge at the earliest, so the hold lands 1.5 s after it at the
    /// latest, whatever the main thread is doing.
    nonisolated static let gpuHoldBound: TimeInterval = 1.5
    /// How long a Play that woke a paused guest waits for the output to start
    /// before the guest is paused again.
    nonisolated static let remoteStartWait: TimeInterval = 8
    /// The commands that wait while a paused guest resumes.
    nonisolated static let queuedCommandLimit = 4
    /// How long the end of an interruption behind the edge waits, in case
    /// another interruption begins at once, before it wakes the guest.
    nonisolated static let interruptionSettle: TimeInterval = 0.5
    /// Added to a wait for the output's verdict to change, so that the look
    /// comes after it.
    nonisolated static let recheckSlack: TimeInterval = 0.05

    /// What the rule says now, over the state the host has read.
    public var mediaVerdict: MediaVerdict {
        guard let media else { return .refuse(.noSession) }
        return MediaRule.verdict(run: mediaRunConditions(media), state: mediaState, now: media.now())
    }

    private func mediaRunConditions(_ media: MediaBackground) -> MediaRunConditions {
        var run = media.run()
        if space.isPaused { run.pausedForSpace = true }
        return run
    }

    // MARK: Inputs

    /// The media session the host reads from Android changed, or went away
    /// (nil). `uptimeMs` is Android's elapsed real time when it was read. In
    /// the background the grace period follows it.
    public func mediaSessionDidChange(_ session: MediaSession?, uptimeMs: Int64? = nil) {
        guard let media else { return }
        mediaState.update(session: session, uptimeMs: uptimeMs, at: media.now())
        reevaluateMedia()
    }

    /// The host's audio output reported something: the stream started or
    /// stopped, another app took the session, a route went away.
    public func audioEvent(_ event: AudioEvent) {
        guard let media else { return }
        mediaState.apply(event, at: media.now())
        switch event {
        case .outputStarted:
            if mediaPhase.remote != nil { remoteDidStart() }
        case .interruptionBegan:
            interruptionBegan(media)
        case .interruptionEnded(let shouldResume):
            interruptionEnded(media, shouldResume: shouldResume)
        case .routeLost:
            // Headphones gone: the iOS convention is to pause.
            if let session = mediaState.session, sessionPlaysMedia {
                send(PendingCommand(command: .pause, package: session.package), media)
            }
        case .outputStopped, .outputReleased, .silence, .sound:
            break
        }
        scheduleRecheck()
        reevaluateMedia()
    }

    /// A command from the Lock Screen, Control Center, AirPods or CarPlay.
    /// It reaches the session the card names, and only if the session offers
    /// it. A command to a guest that paused in the background resumes the guest
    /// first (`resumeForRemote`); a pause or a stop to one that is paused
    /// is already done.
    public func remoteCommand(_ command: RemoteCommand) {
        guard let media else { return }
        // Whoever pauses or stops the media has said it stays so: the Play that
        // an interruption's end has waiting is not sent after it.
        if command == .pause || command == .stop { cancelPendingPlay() }
        guard media.mode().passesMediaThrough, let session = mediaState.session else { return }
        let pending = PendingCommand(command: command, package: session.package)
        switch phase {
        case .foreground, .media:
            send(pending, media)
        case .paused:
            resumeForRemote(media, pending)
        }
    }

    /// The guest restarted itself and its new kernel is up. Nothing the host
    /// knew of the old kernel's media holds: its session, its output and what
    /// waited for it are forgotten, and a guest kept running behind its screen
    /// needs fresh evidence within the grace period to be kept. What the policy
    /// applied to the guest belonged to the old kernel too: the page-cache
    /// trimming, the throttle and the closed microphone are applied again.
    ///
    /// A guest that a remote Play woke behind the edge and that restarts before
    /// its output starts is kept as at the edge, with nothing to show: its
    /// grace period ends in a quiesce unless fresh evidence arrives.
    public func guestDidRestart() {
        guard let media else { return }
        let woken = mediaPhase.remote != nil && phase == .paused && !inForeground && !guestPaused
            && guestRunning
        mediaPhase.runGeneration += 1
        dropRemote()
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        mediaPhase.recovery = nil
        mediaState.reset()
        if woken { phase = .media }
        guard phase == .media else { return }
        if woken {
            applyKeptMeasures(media)
        } else if mediaPhase.measuresApplied {
            media.effects.setPageCacheTrimming(true)
            media.effects.setBackgroundThrottle(true)
        }
        if mediaPhase.microphoneClosed { media.effects.setMicrophoneClosed(true) }
        scheduleRecheck()
        reevaluateMedia()
    }

    // MARK: Asking Android

    /// What `pending` asks of Android's session now, or nil when the session it
    /// was given for is gone or no longer offers it.
    private func resolve(_ pending: PendingCommand, _ media: MediaBackground) -> AndroidMediaOp? {
        guard let session = mediaState.session, session.package == pending.package else { return nil }
        return NowPlayingPlan.op(for: pending.command, state: mediaState, now: media.now())
    }

    /// Sends `pending` to a guest that can be asked, resolved as of now.
    @discardableResult
    private func send(_ pending: PendingCommand, _ media: MediaBackground) -> Bool {
        guard guestReachable, mediaRunConditions(media).allowsMedia,
              let op = resolve(pending, media)
        else { return false }
        if op == .pause || op == .stop { cancelPendingPlay() }
        media.effects.dispatchMedia(op, package: pending.package)
        return true
    }

    /// Forgets the Play that an interruption's end has waiting, and its wait.
    private func cancelPendingPlay() {
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        mediaPhase.recovery = nil
    }

    // MARK: The edge

    /// How the guest stays behind this edge, or nil when it just pauses. Media
    /// is kept only in the media mode, and only while the rule holds.
    private func mediaStay(_ media: MediaBackground) -> MediaStay? {
        guard media.mode() == .media else { return nil }
        let now = media.now()
        switch MediaRule.verdict(run: mediaRunConditions(media), state: mediaState, now: now) {
        case .keep:
            return .running
        case .refuse(.notPlaying), .refuse(.noSound), .refuse(.silent):
            return mediaState.cardIsKept(at: now) ? .card : nil
        case .refuse:
            return nil
        }
    }

    /// The edge in the media mode. The order is the keep-running job's: the
    /// bound on the hold is armed before anything can wait, Android's screen
    /// goes off before the hold lands (a screen that is drawing when it does
    /// leaves its threads waiting on a GPU that does not answer), and the
    /// guest's storage is written back last, inside the edge's budget.
    private func enterBackgroundForMedia(_ media: MediaBackground, stay: MediaStay, until deadline: DispatchTime) {
        if stay == .running { setAudioBackground(.media) }
        media.effects.armGuestGPUHold(after: Self.gpuHoldBound)
        turnAndroidScreenOff(media, before: deadline)
        effects.holdGuestGPU()
        gpuHeld = true
        switch stay {
        case .running:
            effects.flushGuest(until: deadline)
            applyKeptMeasures(media)
            closeMicrophone(media)
            phase = .media
            scheduleRecheck()
            // The wait for the screen may have outlasted the sound window.
            reevaluateMedia()
        case .card:
            setAudioBackground(.paused)
            suspendForBackground(until: deadline)
            phase = .paused
        }
    }

    private func turnAndroidScreenOff(_ media: MediaBackground, before deadline: DispatchTime) {
        guard media.effects.guestDisplayActive != false else { return }
        media.effects.pressPowerKey()
        mediaPhase.screenTurnedOff = true
        let limit = min(deadline, DispatchTime.now() + .milliseconds(1500))
        _ = media.effects.waitForGuestDisplayOff(until: limit)
    }

    // MARK: Behind the edge

    /// Looks at the rule again and starts or ends the grace period. Only a
    /// guest kept running has one: a verdict that fails starts it, and a
    /// verdict that holds again ends it. A period that is running changes
    /// length when the session's state does (25 s while it waits for
    /// something), and the new length counts from when the media was lost.
    private func reevaluateMedia() {
        guard let media, phase == .media else { return }
        let now = media.now()
        if MediaRule.verdict(run: mediaRunConditions(media), state: mediaState, now: now).keeps {
            cancelGrace()
            return
        }
        let duration = MediaRule.grace(for: mediaState.session)
        if var grace = mediaPhase.grace {
            guard grace.duration != duration else { return }
            grace.timer.cancel()
            grace.duration = duration
            grace.timer = startGraceTimer(media, after: max(grace.lossAt + duration - now, 0))
            mediaPhase.grace = grace
        } else {
            let hold = media.timers.keepScheduled(named: "media-grace")
            mediaPhase.grace = .init(
                timer: startGraceTimer(media, after: duration), hold: hold, lossAt: now, duration: duration)
        }
    }

    private func startGraceTimer(_ media: MediaBackground, after seconds: TimeInterval) -> any PauseTimerHandle {
        media.timers.schedule(after: seconds) { [weak self] in self?.graceDidEnd() }
    }

    /// Nothing played again in the grace period: the guest pauses exactly as
    /// at a Pause edge, and the card stays.
    private func graceDidEnd() {
        guard let media, phase == .media, let grace = mediaPhase.grace else { return }
        mediaPhase.grace = nil
        if MediaRule.verdict(run: mediaRunConditions(media), state: mediaState, now: media.now()).keeps {
            grace.hold.cancel()
            return
        }
        quiesceFromMedia(reason: "media ended")
        grace.hold.cancel()
    }

    /// Asks the guest nothing more and pauses it, with the whole of the
    /// edge's budget from now.
    private func quiesceFromMedia(reason: String) {
        endMediaRunning()
        setAudioBackground(.paused)
        effects.quiesceGuest(reason: reason, until: DispatchTime.now() + Self.edgeBudget)
        guestPaused = true
        runClock?.pause()
        phase = .paused
    }

    /// Looks at the rule again when the output's verdict next changes by
    /// itself: the sound window of a stopped stream ends, or the minute that
    /// a new stream gets after silence does.
    private func scheduleRecheck() {
        mediaPhase.recheck?.cancel()
        mediaPhase.recheck = nil
        guard let media, phase == .media, let next = mediaState.output.nextChange(at: media.now()) else { return }
        let wait = max(next - media.now(), 0) + Self.recheckSlack
        mediaPhase.recheck = media.timers.schedule(after: wait) { [weak self] in
            self?.mediaPhase.recheck = nil
            self?.reevaluateMedia()
            self?.scheduleRecheck()
        }
    }

    private func cancelGrace() {
        mediaPhase.grace?.timer.cancel()
        mediaPhase.grace?.hold.cancel()
        mediaPhase.grace = nil
    }

    // MARK: Interruptions

    /// Whether the session says it plays local media. An output that has just
    /// released its stream still has a session that plays, and what an
    /// interruption or a lost route must stop.
    private var sessionPlaysMedia: Bool {
        mediaState.session.map { MediaRule.refusal(of: $0) == nil } ?? false
    }

    /// Another app, a call or Siri took the audio session. If Android's media
    /// plays, it is paused: in front by asking Android, and behind the edge
    /// by pausing the guest at once, under an assertion, because iOS suspends
    /// an interrupted background audio app and a guest must not freeze
    /// mid-write. Each beginning decides afresh whether its end may play the
    /// session again, except one that overtakes an end still waiting, which
    /// inherits it.
    private func interruptionBegan(_ media: MediaBackground) {
        guard guestRunning, !terminating else { return }
        let overtaken = mediaPhase.recoveryTimer != nil || mediaPhase.recovery?.ended == true
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        // An end that waited for the guest is overtaken: the interruption is
        // under way again, and its own end decides.
        if overtaken { mediaPhase.recovery?.ended = false }
        if let session = mediaState.session, sessionPlaysMedia {
            var paused = false
            switch phase {
            case .foreground:
                paused = send(PendingCommand(command: .pause, package: session.package), media)
            case .media:
                send(PendingCommand(command: .pause, package: session.package), media)
                let hold = media.timers.keepScheduled(named: "media-interruption")
                quiesceFromMedia(reason: "interruption")
                hold.cancel()
                paused = true
            case .paused:
                break
            }
            if paused {
                mediaPhase.recovery = .init(package: session.package, run: mediaPhase.runGeneration)
                return
            }
        }
        if !overtaken { mediaPhase.recovery = nil }
    }

    /// The interruption ended. Media that it paused plays again when iOS says
    /// it should: at once in front, and behind the edge by waking the guest
    /// first, as a remote Play does, after a short wait for another
    /// interruption that may follow at once.
    private func interruptionEnded(_ media: MediaBackground, shouldResume: Bool) {
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        guard mediaPhase.recovery != nil else { return }
        guard shouldResume else {
            mediaPhase.recovery = nil
            return
        }
        switch phase {
        case .foreground, .media:
            recover(media)
        case .paused:
            mediaPhase.recoveryTimer = media.timers.schedule(after: Self.interruptionSettle) { [weak self] in
                guard let self, let media = self.media else { return }
                self.mediaPhase.recoveryTimer = nil
                self.recover(media)
            }
        }
    }

    /// Plays the session that an interruption paused, if it is still the same
    /// run and the same session. A guest that is still coming back from a
    /// pause cannot be asked yet: the Play waits for it.
    private func recover(_ media: MediaBackground) {
        guard var recovery = mediaPhase.recovery else { return }
        guard recovery.run == mediaPhase.runGeneration else {
            mediaPhase.recovery = nil
            return
        }
        let pending = PendingCommand(command: .play, package: recovery.package)
        switch phase {
        case .foreground, .media:
            if resumesInFlight > 0 {
                recovery.ended = true
                mediaPhase.recovery = recovery
                return
            }
            mediaPhase.recovery = nil
            send(pending, media)
        case .paused:
            mediaPhase.recovery = nil
            resumeForRemote(media, pending)
        }
    }

    /// The last resume finished: the Play that an interruption's end waited
    /// for goes out now, if the guest can be asked, and is spent either way,
    /// so no later resume sends it.
    private func playAfterInterruptionOnceAwake() {
        guard resumesInFlight == 0, mediaPhase.recovery?.ended == true else { return }
        guard let media, phase == .foreground || phase == .media else {
            mediaPhase.recovery = nil
            return
        }
        recover(media)
    }

    // MARK: A command that wakes the guest

    /// Plays, or does what a command asks, with the guest paused behind the
    /// edge: iOS has resumed the application for it. The sink claims the
    /// audio session first (`AudioBackground.media`), the guest resumes under
    /// an assertion, the command goes out, and the output has
    /// `remoteStartWait` to start. If it starts, the audio mode keeps the
    /// application running and the guest is kept as at the edge; if not, the
    /// guest is paused again. A command waits for the guest and is resolved
    /// again as it goes out, for the session it was given for.
    private func resumeForRemote(_ media: MediaBackground, _ pending: PendingCommand) {
        if var remote = mediaPhase.remote {
            if remote.resumed {
                send(pending, media)
            } else if remote.queued.count < Self.queuedCommandLimit {
                remote.queued.append(pending)
                mediaPhase.remote = remote
            }
            return
        }
        guard guestRunning, !terminating, guestPaused, !inForeground, !space.isPaused,
              mediaRunConditions(media).allowsMedia, media.mode() == .media,
              mediaState.cardIsKept(at: media.now()),
              let op = resolve(pending, media), op != .pause, op != .stop
        else { return }
        mediaPhase.remoteGeneration += 1
        let generation = mediaPhase.remoteGeneration
        mediaPhase.remote = .init(
            generation: generation, hold: media.timers.keepScheduled(named: "media-remote"), queued: [pending])
        setAudioBackground(.media)
        closeMicrophone(media)
        guestPaused = false
        resumesInFlight += 1
        effects.resumeGuest { [weak self] in self?.remoteResumeFinished(generation) }
    }

    private func remoteResumeFinished(_ generation: Int) {
        resumeFinished()
        guard let media, var remote = mediaPhase.remote, remote.generation == generation else {
            // The return to the foreground, or the end of the run, dropped it
            // meanwhile.
            restoreAfterMedia()
            return
        }
        // Whatever waited goes out now, to the guest and the session it is
        // asked of today.
        for pending in remote.queued { send(pending, media) }
        remote.queued = []
        remote.resumed = true
        mediaPhase.remote = remote
        if remote.startedEarly {
            finishRemote(media)
            reevaluateMedia()
        } else {
            remote.wait = media.timers.schedule(after: Self.remoteStartWait) { [weak self] in
                self?.remoteDidTimeOut(generation)
            }
            mediaPhase.remote = remote
        }
    }

    /// The output started. If the guest has not finished resuming, what waits
    /// for it still goes out when it does.
    private func remoteDidStart() {
        guard let media, var remote = mediaPhase.remote else { return }
        guard remote.resumed else {
            remote.startedEarly = true
            mediaPhase.remote = remote
            return
        }
        finishRemote(media)
    }

    /// The woken guest plays: the remote wait ends and the guest is kept as at
    /// the edge.
    private func finishRemote(_ media: MediaBackground) {
        guard let remote = mediaPhase.remote else { return }
        remote.wait?.cancel()
        remote.hold.cancel()
        mediaPhase.remote = nil
        guard phase == .paused, !inForeground, !guestPaused else { return }
        applyKeptMeasures(media)
        phase = .media
        scheduleRecheck()
    }

    private func remoteDidTimeOut(_ generation: Int) {
        guard let remote = mediaPhase.remote, remote.generation == generation, phase == .paused else { return }
        mediaPhase.remote = nil
        setAudioBackground(.paused)
        effects.quiesceGuest(reason: "media did not start", until: DispatchTime.now() + Self.edgeBudget)
        guestPaused = true
        runClock?.pause()
        // The assertion stays until the quiesce has run.
        remote.hold.cancel()
    }

    /// A remote wake no longer applies: its waits and its assertion end, and
    /// its late resume does nothing.
    private func dropRemote() {
        if let remote = mediaPhase.remote {
            remote.wait?.cancel()
            remote.hold.cancel()
            mediaPhase.remote = nil
        }
        mediaPhase.remoteGeneration += 1
    }

    // MARK: What the phase applies and takes back

    private func setAudioBackground(_ mode: AudioBackground) {
        guard let media, mediaPhase.audio != mode else { return }
        mediaPhase.audio = mode
        media.effects.setAudioBackground(mode)
    }

    private func applyKeptMeasures(_ media: MediaBackground) {
        guard !mediaPhase.measuresApplied else { return }
        mediaPhase.measuresApplied = true
        media.effects.setPageCacheTrimming(true)
        media.effects.setBackgroundThrottle(true)
    }

    private func closeMicrophone(_ media: MediaBackground) {
        guard !mediaPhase.microphoneClosed else { return }
        mediaPhase.microphoneClosed = true
        media.effects.setMicrophoneClosed(true)
    }

    /// The guest stops being kept running: nothing waits any more, and it
    /// returns to full speed before anything else is asked of it, so that a
    /// quiesce is not throttled.
    private func endMediaRunning() {
        cancelGrace()
        mediaPhase.recheck?.cancel()
        mediaPhase.recheck = nil
        dropRemote()
        guard let media, mediaPhase.measuresApplied else { return }
        mediaPhase.measuresApplied = false
        media.effects.setBackgroundThrottle(false)
        media.effects.setPageCacheTrimming(false)
    }

    /// The application is back in the foreground: the output plays as it
    /// always has.
    private func endMediaBackground() {
        endMediaRunning()
        setAudioBackground(.front)
    }

    /// The screen and the microphone come back once the guest runs in the
    /// foreground: the screen needs the GPU and a running guest. The power key
    /// is pressed only for a display read off: one that is on, or that cannot
    /// be read after the wait for it to go off ran out, would be turned off by
    /// it.
    private func restoreAfterMedia() {
        guard let media, inForeground, resumesInFlight == 0, !guestPaused else { return }
        if mediaPhase.screenTurnedOff {
            mediaPhase.screenTurnedOff = false
            if media.effects.guestDisplayActive == false { media.effects.pressPowerKey() }
        }
        if mediaPhase.microphoneClosed {
            mediaPhase.microphoneClosed = false
            media.effects.setMicrophoneClosed(false)
        }
    }

    /// The run ended: nothing of the media is left. What the phase did to the
    /// host is given back before its record of it goes: the microphone opens,
    /// and the runtime's audio mode returns to the front, because it stays
    /// with the process and the next guest would start under it.
    func endMediaRun() {
        endMediaRunning()
        mediaPhase.recoveryTimer?.cancel()
        mediaPhase.recoveryTimer = nil
        mediaPhase.recovery = nil
        mediaPhase.runGeneration += 1
        if let media, mediaPhase.microphoneClosed { media.effects.setMicrophoneClosed(false) }
        mediaPhase.microphoneClosed = false
        mediaPhase.screenTurnedOff = false
        setAudioBackground(.front)
        mediaState.reset()
        if phase == .media { phase = .paused }
    }
}
