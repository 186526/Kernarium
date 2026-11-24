// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Everything Andarium decides about the guest across a lifecycle edge, as one
/// pure value: what the guest is doing (`RunState`), what an interruption owes
/// (`Interruption`), and what the host knows of Android's media
/// (`MediaState`). An input goes in with the application's settings and the
/// time, the state changes in one place, and a list of effects comes out for
/// `PauseController` to carry out. Nothing here calls the runtime, a timer or
/// the clock, so the whole of it is checked over every short sequence of
/// inputs (`MediaModelTests`).
///
/// A state that could not be reached is not representable: whether a guest
/// is kept, waking, paused or resuming is one case of `RunState`, an
/// interruption's recovery is one case of `Interruption`, and an automatic
/// Play exists only inside a case that can spend it. The rules, by owner:
///
/// - The media rule (`MediaRule`) keeps the guest running behind the edge
///   while Android's media plays, and its grace period (10 s, or 25 s while
///   the session waits) ends in a quiesce.
/// - An interruption pauses what plays now (current evidence, `MediaState`),
///   quiesces a guest kept behind the edge, and its end may play the same
///   session again if the end is recent (`recoveryAge`) and its card is still
///   kept (an interruption that is outstanding holds the card for as long as
///   it lasts, in front and behind the edge, so that playback resumes
///   whenever the system says it should; the ten minutes are an ordinary
///   pause's); a Pause or Stop by the person, a route loss, a new interruption,
///   another session or the next background edge ends that, and no Play goes
///   out for an interruption that paused nothing.
/// - A route loss must end playback whatever the session offers: Pause when
///   it offers it, else Stop, else the guest behind the edge is quiesced. In
///   front with neither offered, the loss stands for a short while
///   (`carriedLossBound`): the next edge does not keep the guest running for
///   that session.
/// - What the guest owes the media is never dropped: a Pause that an
///   interruption, the route or the person asked for while the guest could not
///   be asked (`OwedPause`), and a quiesce that waits for a resume
///   (`OwedQuiesce`, with the process kept scheduled meanwhile). An edge, a
///   command that is queued or does not fit, or a return to the foreground
///   carries it on; it ends when it is sent, or when the person asks for a
///   Play, the session changes or Android says it no longer plays. A Pause
///   that the session cannot be asked for stays unpaid until it can (`Ledger`).
/// - A guest paused behind the edge with a card that is kept wakes for a
///   remote command and waits `remoteStartWait` for its output.
/// - A quiesce asked while a resume is outstanding is owed until that resume
///   completes, and a return that finds a quiesce owed asks for no new resume,
///   so repeated edges cannot grow the runtime's queue: at most
///   `resumeBound` resumes are ever outstanding, the retry of a space pause
///   and the person's resume of one included, and a space pause that would ask
///   for one more does not begin.
struct BackgroundMediaMachine {
    // MARK: Constants

    /// The bound on the GPU hold at the edge: iOS first denies the GPU 2.7 s
    /// after the edge at the earliest, so the hold lands 1.5 s after it at the
    /// latest, whatever the main thread is doing.
    static let gpuHoldBound = 1.5
    /// How long a Play that woke a paused guest waits for the output to start
    /// before the guest is paused again.
    static let remoteStartWait = 8.0
    /// The commands that wait while a paused guest resumes.
    static let queuedCommandLimit = 4
    /// How long the end of an interruption behind the edge waits, in case
    /// another interruption begins at once, before it wakes the guest.
    static let interruptionSettle = 0.5
    /// Added to a wait for the output's verdict to change, so that the look
    /// comes after it.
    static let recheckSlack = 0.05
    /// How old the end of an interruption may be when its Play goes out: a
    /// recovery that waited longer than this for a timer, a resume or an
    /// edge is no longer the person's moment.
    static let recoveryAge = 5.0
    /// How long a route loss that nothing could end (a session that offers
    /// neither Pause nor Stop, in front) still keeps the next edge from
    /// leaving the guest running.
    static let carriedLossBound = 10.0

    // MARK: Types

    enum TimerKind: Hashable, CaseIterable, Sendable {
        case outputRecheck, grace, interruptionSettle, remoteStartWait
    }

    /// What keeps the process scheduled while the policy waits on iOS.
    enum AssertionKind: Equatable, Sendable {
        case mediaGrace, mediaRemote
        /// A quiesce is owed to a resume that is outstanding.
        case mediaQuiesce
    }

    enum SpaceState: Equatable, Sendable { case none, paused }

    /// A session of one guest run that something is about.
    struct Target: Equatable, Sendable {
        var package: String
        var run: Int
    }

    /// A Pause the guest owes the media but cannot be asked for yet. It ends
    /// when it is sent, or when the person asks for something else of the
    /// session; nothing else drops it.
    struct OwedPause: Equatable, Sendable {
        enum Origin: Equatable, Sendable {
            /// An interruption began while the guest resumed: its end may
            /// play the session again if the Pause really went out.
            case interruption
            /// The route was lost: nothing plays by itself afterwards, and a
            /// session that offers no way to end the playback is carried to
            /// the next edge.
            case routeLoss
            /// The person paused or stopped: nothing plays by itself.
            case person
        }
        /// What ends the playback: the operation that was asked, or the one
        /// that is the next best for a route loss.
        enum Ending: Equatable, Sendable {
            case pause, stop, pauseElseStop, stopElsePause

            fileprivate var stopsFirst: Bool { self == .stop || self == .stopElsePause }
        }
        var target: Target
        var origin: Origin
        var ending: Ending

        /// What is owed to one session is one Pause: whichever of the two ends
        /// the playback pays both, and the stronger claim names the origin (a
        /// route loss, then the person, then an interruption).
        func merged(with other: OwedPause) -> OwedPause {
            guard other.target == target else { return other }
            var result = self
            let rank: (Origin) -> Int = { $0 == .routeLoss ? 2 : $0 == .person ? 1 : 0 }
            if rank(other.origin) > rank(origin) { result.origin = other.origin }
            if other.ending != ending {
                result.ending = ending.stopsFirst && other.ending.stopsFirst ? .stopElsePause : .pauseElseStop
            }
            return result
        }
    }

    /// A quiesce the guest owes while a resume is outstanding, and the Pause
    /// it stands for: a guest that is not suspended after all (the person
    /// returned first) still owes the media that Pause.
    struct OwedQuiesce: Equatable, Sendable {
        var reason: String
        var pause: OwedPause?
    }

    /// The end of an interruption that may play the session again, and when
    /// it ended.
    struct Recovery: Equatable, Sendable {
        var target: Target
        var endedAt: Double
    }

    /// What the guest owes the media, one claim per session and run: the
    /// Pause or Stop that an interruption, the route or the person asked for
    /// and that has not gone out. A claim is sent as soon as the guest can be
    /// asked and the session offers a way, and ends only then, when the guest
    /// is paused (the quiesce ends the playback), or when the session stops
    /// playing, changes, plays afresh, or the person asks for a Play. A route
    /// loss that nothing could end expires: it keeps the next edge from
    /// leaving the guest running for a short while only.
    struct Ledger: Equatable, Sendable {
        struct Entry: Equatable, Sendable {
            var owed: OwedPause
            var at: Double
            var expires: Double?
        }

        private(set) var entries: [Entry] = []

        var isEmpty: Bool { entries.isEmpty }

        /// What is owed to `package` (the claims on one session are one).
        func owed(for package: String?) -> OwedPause? {
            guard let package else { return nil }
            return entries.first { $0.owed.target.package == package }?.owed
        }

        /// Owes `owed`: what is already owed to the same session is one claim
        /// with it, and the claim that lapses stays so only if every claim in
        /// it does.
        mutating func owe(_ owed: OwedPause, at: Double, expires: Double? = nil) {
            if let index = entries.firstIndex(where: { $0.owed.target == owed.target }) {
                let known = entries[index]
                entries[index] = Entry(
                    owed: known.owed.merged(with: owed), at: min(known.at, at),
                    expires: known.expires.flatMap { first in expires.map { max(first, $0) } })
            } else {
                entries.append(Entry(owed: owed, at: at, expires: expires))
            }
        }

        /// A Pause or Stop went out to `package`: nothing more is owed to it.
        mutating func settle(package: String) {
            entries.removeAll { $0.owed.target.package == package }
        }

        /// The guest is paused or ended, or the person asked for a Play:
        /// nothing is owed to anyone.
        mutating func discharge() { entries.removeAll() }

        mutating func expire(at now: Double) {
            entries.removeAll { entry in entry.expires.map { now > $0 } ?? false }
        }

        /// A frame of Android's session came: what was owed to another
        /// session, to one that plays afresh or to one that no longer plays is
        /// no longer owed.
        mutating func cancel(selected package: String?, playing: Bool, playsAfresh: Bool) {
            entries.removeAll { $0.owed.target.package != package || playsAfresh || !playing }
        }

        /// An interruption's claim that was never sent is dropped by its end.
        mutating func dropInterruption() -> Bool {
            let before = entries.count
            entries.removeAll { $0.owed.origin == .interruption }
            return entries.count != before
        }
    }

    enum Resume: Equatable, Sendable {
        case awake
        case resuming(inFlight: Int, generation: Int, owed: OwedPause?)
    }

    enum Grace: Equatable, Sendable {
        /// The rule holds.
        case keeping
        /// The rule failed at `lossAt`, and the guest is quiesced `duration`
        /// after it unless the rule holds again.
        case inGrace(lossAt: Double, duration: Double)
    }

    enum WakeOrigin: Equatable, Sendable {
        case user
        /// The end of an interruption of this session's playback.
        case interruption(package: String)
    }

    /// What a wake that was ended meanwhile still owes: the end of the
    /// session it woke for, if there was one.
    struct Cancelled: Equatable, Sendable {
        var pause: OwedPause?
    }

    enum WakeStage: Equatable, Sendable {
        /// The guest is coming back. `queue` is what the person asked and
        /// `autoPlay` the interruption's Play; both go out when it is back.
        /// `cancelled` names what the person (or the route) ended meanwhile:
        /// the completion ends that playback and pauses the guest, and the
        /// commands behind it never go out.
        case resuming(startedEarly: Bool, queue: [PendingCommand], autoPlay: Recovery?, cancelled: Cancelled?)
        /// The commands went out; the output has `remoteStartWait`.
        case waitingForOutput
    }

    /// What an interruption's end may do, and the one place it is recorded.
    enum Interruption: Equatable, Sendable {
        case none
        /// An interruption is under way and paused this session (or owes it
        /// the Pause, `OwedPause`): its end, with the system's advice, plays
        /// it again.
        case interrupted(Target)
        /// The end came behind the edge: a short wait in case another
        /// interruption begins at once, then the guest wakes and plays.
        case settlingBackground(Recovery)
        /// The end came while the foreground resume was under way: the Play
        /// goes out when that resume (`generation`) completes, and no other.
        case awaitingForegroundResume(Recovery, generation: Int)
    }

    enum RunState: Equatable, Sendable {
        /// No guest runs. A guest that starts while the application is out of
        /// the foreground is paused at once.
        case noGuest(inForeground: Bool, gpuHeld: Bool)
        case foreground(resume: Resume, space: SpaceState)
        /// Out of the foreground with the guest paused. `resuming` counts the
        /// resumes still outstanding, and `owedQuiesce` the quiesce that waits
        /// for the last of them.
        case backgroundPaused(space: SpaceState, resuming: Int, owedQuiesce: OwedQuiesce?)
        /// Out of the foreground with the guest running behind its screen.
        case backgroundMedia(grace: Grace, resuming: Int)
        /// Out of the foreground with the guest woken by a command.
        case backgroundWaking(stage: WakeStage, origin: WakeOrigin, generation: Int, resuming: Int)
        /// The application will exit. Where it was is kept: a guest that
        /// starts after this finds the screen and the GPU as they were.
        case terminated(inForeground: Bool, gpuHeld: Bool)
    }

    /// What the application says, read at each input.
    struct Environment: Equatable, Sendable {
        var mode: BackgroundMode = .pause
        var run = MediaRunConditions()
        /// Whether Android's display is on, or nil when the runtime cannot say.
        var displayActive: Bool?
    }

    enum Input {
        case guestDidStart, guestDidEnd, guestDidRestart
        case willResignActive, didEnterBackground, willEnterForeground, willTerminate
        case resumeCompleted(generation: Int)
        /// A session read from Android, from the guest run `guestRun`: a frame
        /// of an earlier run is not current.
        case mediaSession(MediaSession?, uptimeMs: Int64?, guestRun: Int)
        case audio(AudioEvent)
        case remote(RemoteCommand)
        case timer(TimerKind, token: Int)
        case beginSpacePause, spacePauseRunning, resumeFromSpacePause
        /// The pauser's retry wakes the guest before it suspends it once more.
        case spaceRetryWake
        /// Looks at the rule again, after the edge has waited for the screen.
        case look
    }

    enum Effect: Equatable {
        case armGPUHold(after: Double)
        case pressPowerKey, waitDisplayOff
        case holdGPU, releaseGPU
        case flush(wait: Bool)
        case quiesce(reason: String, wait: Bool)
        case resumeGuest(generation: Int)
        case beginSpacePauser, endSpacePauser, resumeSpacePauser(generation: Int)
        /// The retry's wake: a resume like any other, whose completion also
        /// lets the pauser go on.
        case wakeForSpaceRetry(generation: Int)
        case setTrim(Bool), setThrottle(Bool), setMicClosed(Bool), setAudio(AudioBackground)
        case dispatch(AndroidMediaOp, package: String)
        case armMarker, disarmMarker, pauseRunClock, resumeRunClock
        case beginAssertion(AssertionKind), endAssertion(AssertionKind)
        case armTimer(TimerKind, after: Double, token: Int), cancelTimer(TimerKind)
    }

    // MARK: State

    private(set) var run = RunState.noGuest(inForeground: true, gpuHeld: false)
    private(set) var interruption = Interruption.none
    private(set) var media = MediaState()
    /// Bumped when a guest run begins, ends or restarts: what was asked of one
    /// guest is not asked of another, and a frame read of one is not current
    /// for the next.
    private(set) var runGeneration = 0
    private(set) var resumeGeneration = 0
    /// Resumes at or below this were asked of a run that is over: their
    /// completions only arrive.
    private var resumeFloor = 0
    private var timerToken = 0
    private(set) var screenTurnedOff = false
    private(set) var microphoneClosed = false
    private(set) var audio = AudioBackground.front
    private(set) var armedTimers: [TimerKind: Int] = [:]
    private(set) var assertions: Set<AssertionKind> = []
    private(set) var markerArmed = false
    private(set) var clockPaused = false
    /// The session the person paused or stopped while it played, or whose
    /// playback a route loss ended: what an interruption does next does not
    /// make it theirs to resume.
    private(set) var personPaused: String?
    /// What was owed to the media and not paid (`Ledger`).
    private(set) var ledger = Ledger()

    private var env = Environment()
    private var now = 0.0
    private var out: [Effect] = []

    // MARK: What the state says

    /// What the application shows as the phase.
    var phase: PauseController.Phase {
        switch run {
        case .noGuest(let inForeground, _): inForeground ? .foreground : .paused
        case .foreground: .foreground
        case .backgroundMedia: .media
        case .backgroundPaused, .backgroundWaking, .terminated: .paused
        }
    }

    var inForeground: Bool {
        switch run {
        case .noGuest(let inForeground, _): inForeground
        case .foreground: true
        case .terminated(let inForeground, _): inForeground
        default: false
        }
    }

    var gpuHeld: Bool {
        switch run {
        case .noGuest(_, let held): held
        case .terminated(_, let held): held
        case .backgroundPaused, .backgroundMedia, .backgroundWaking: true
        case .foreground: false
        }
    }

    var guestRunning: Bool {
        switch run {
        case .noGuest, .terminated: false
        default: true
        }
    }

    var isSpacePaused: Bool {
        switch run {
        case .foreground(_, .paused), .backgroundPaused(.paused, _, _): true
        default: false
        }
    }

    /// Resumes asked and not yet returned.
    var resumesInFlight: Int {
        switch run {
        case .foreground(.resuming(let inFlight, _, _), _): inFlight
        case .backgroundPaused(_, let resuming, _): resuming
        case .backgroundMedia(_, let resuming): resuming
        case .backgroundWaking(.resuming, _, _, let resuming): resuming + 1
        case .backgroundWaking(.waitingForOutput, _, _, let resuming): resuming
        default: 0
        }
    }

    /// The session an interruption holds while it lasts, or its recovery
    /// waits (an interruption that ended and whose Play is still on its way):
    /// the interruption keeps its claim and the card past the retention of an
    /// ordinary pause, because playback resumes whenever the system says it
    /// should, however long the interruption was.
    var heldPackage: String? {
        switch interruption {
        case .interrupted(let target):
            return target.run == runGeneration ? target.package : nil
        case .settlingBackground(let recovery), .awaitingForegroundResume(let recovery, _):
            return recovery.target.run == runGeneration ? recovery.target.package : nil
        case .none:
            if case .backgroundWaking(.resuming(_, _, let autoPlay?, _), _, _, _) = run, autoPlay.target.run == runGeneration {
                return autoPlay.target.package
            }
            return nil
        }
    }

    /// Whether the guest's output counts: the guest runs, or is about to.
    var guestLiveForAudio: Bool {
        switch run {
        case .foreground(_, .none), .backgroundMedia, .backgroundWaking: true
        default: false
        }
    }

    /// The guest is awake in front: nothing is still resuming and none is
    /// paused for space.
    var guestIsAwake: Bool {
        switch run {
        case .noGuest(true, _), .foreground(.awake, .none): true
        default: false
        }
    }

    /// The guest can be asked something over the adb connection, and a
    /// command can be sent to Android: it is awake in front, or it runs behind
    /// its screen for media (kept, or woken for a command and back) and no
    /// resume is under way.
    var guestCanBeAsked: Bool {
        switch run {
        case .foreground(.awake, .none): true
        case .backgroundMedia(_, let resuming): resuming == 0
        case .backgroundWaking(.waitingForOutput, _, _, let resuming): resuming == 0
        default: false
        }
    }

    /// The level the host's audio output must be at for this state.
    var desiredAudio: AudioBackground {
        switch run {
        case .noGuest, .foreground: .front
        case .backgroundMedia, .backgroundWaking: .media
        case .backgroundPaused: .paused
        case .terminated: audio
        }
    }

    private var effectiveRun: MediaRunConditions {
        var conditions = env.run
        if isSpacePaused { conditions.pausedForSpace = true }
        return conditions
    }

    /// What the rule says now.
    func verdict(run conditions: MediaRunConditions, at time: Double) -> MediaVerdict {
        var conditions = conditions
        if isSpacePaused { conditions.pausedForSpace = true }
        guard guestRunning else { return .refuse(.noSession) }
        return MediaRule.verdict(run: conditions, state: media, now: time)
    }

    /// How many resumes may be outstanding at once (D8): the runtime serves
    /// them in order, and a person who toggles the space pause faster than
    /// the guest wakes asks for no more of it.
    static let resumeBound = 2

    /// Whether `spacePause` can begin: the guest runs, is not paused, and has
    /// no more resumes outstanding than the bound lets one more follow.
    var canBeginSpacePause: Bool {
        guard resumesInFlight < Self.resumeBound else { return false }
        switch run {
        case .foreground(_, .none), .backgroundMedia, .backgroundWaking: return true
        default: return false
        }
    }

    /// Whether the person's resume of a space pause can begin: the resumes
    /// still outstanding leave room for one more.
    var canResumeFromSpacePause: Bool {
        guard resumesInFlight < Self.resumeBound else { return false }
        if case .foreground(_, .paused) = run { return true }
        return false
    }

    /// Whether the pauser's retry may wake the guest: the guest is paused for
    /// space, and its wake is one more resume the bound has room for.
    var canWakeForSpaceRetry: Bool {
        guard resumesInFlight < Self.resumeBound else { return false }
        switch run {
        case .foreground(_, .paused), .backgroundPaused(.paused, _, _): return true
        default: return false
        }
    }

    // MARK: Inputs

    mutating func handle(_ input: Input, env: Environment, at now: Double) -> [Effect] {
        self.env = env
        self.now = now
        out = []
        // A route loss that nothing could end is carried for a short bound,
        // whichever input comes first after it.
        ledger.expire(at: now)
        switch input {
        case .guestDidStart: guestDidStart()
        case .guestDidEnd: guestDidEnd()
        case .guestDidRestart: guestDidRestart()
        case .willResignActive: willResignActive()
        case .didEnterBackground: didEnterBackground()
        case .willEnterForeground: willEnterForeground()
        case .willTerminate: willTerminate()
        case .resumeCompleted(let generation): resumeCompleted(generation)
        case .mediaSession(let session, let uptimeMs, let guestRun): mediaSessionDidChange(session, uptimeMs, guestRun)
        case .audio(let event): audioEvent(event)
        case .remote(let command): remoteCommand(command)
        case .timer(let kind, let token): timerFired(kind, token)
        case .beginSpacePause: beginSpacePause()
        case .spacePauseRunning: spacePauseRunning()
        case .resumeFromSpacePause: resumeFromSpacePause()
        case .spaceRetryWake: spaceRetryWake()
        case .look: syncBackgroundMedia()
        }
        payLedger()
        media.held = heldPackage
        let effects = out
        out = []
        return effects
    }

    // MARK: Helpers

    private mutating func emitAudio(_ mode: AudioBackground) {
        guard audio != mode else { return }
        audio = mode
        out.append(.setAudio(mode))
    }

    private mutating func armTimer(_ kind: TimerKind, after seconds: Double) {
        if armedTimers[kind] != nil { out.append(.cancelTimer(kind)) }
        timerToken += 1
        armedTimers[kind] = timerToken
        out.append(.armTimer(kind, after: max(seconds, 0), token: timerToken))
    }

    private mutating func cancelTimer(_ kind: TimerKind) {
        guard armedTimers.removeValue(forKey: kind) != nil else { return }
        out.append(.cancelTimer(kind))
    }

    private mutating func beginAssertion(_ kind: AssertionKind) {
        if assertions.insert(kind).inserted { out.append(.beginAssertion(kind)) }
    }

    private mutating func endAssertion(_ kind: AssertionKind) {
        if assertions.remove(kind) != nil { out.append(.endAssertion(kind)) }
    }

    private mutating func setMarker(_ armed: Bool) {
        if armed {
            markerArmed = true
            out.append(.armMarker)
        } else if markerArmed {
            markerArmed = false
            out.append(.disarmMarker)
        }
    }

    private mutating func setClockPaused(_ paused: Bool) {
        if paused, !clockPaused {
            clockPaused = true
            out.append(.pauseRunClock)
        } else if !paused, clockPaused {
            clockPaused = false
            out.append(.resumeRunClock)
        }
    }

    private mutating func closeMicrophone() {
        guard !microphoneClosed else { return }
        microphoneClosed = true
        out.append(.setMicClosed(true))
    }

    private mutating func openMicrophone() {
        guard microphoneClosed else { return }
        microphoneClosed = false
        out.append(.setMicClosed(false))
    }

    private mutating func applyMeasures() {
        out.append(.setTrim(true))
        out.append(.setThrottle(true))
    }

    private mutating func removeMeasures() {
        out.append(.setThrottle(false))
        out.append(.setTrim(false))
    }

    /// Drops what an interruption's end would do, and its wait.
    private mutating func cancelInterruption() {
        if case .settlingBackground = interruption { cancelTimer(.interruptionSettle) }
        interruption = .none
    }

    /// Asks Android's session `package` for what `command` means now, if the
    /// guest can be asked and the session offers it.
    @discardableResult
    private mutating func send(_ command: RemoteCommand, to package: String) -> Bool {
        guard guestCanBeAsked, env.mode.passesMediaThrough, effectiveRun.allowsMedia,
              let session = media.session, session.package == package,
              let op = NowPlayingPlan.op(for: command, state: media, now: now)
        else { return false }
        out.append(.dispatch(op, package: package))
        // What ends the playback pays a route loss that was carried.
        if op == .pause || op == .stop { ledger.settle(package: package) }
        return true
    }

    /// The screen and the microphone come back once the guest runs in the
    /// foreground: the screen needs the GPU and a running guest. The power key
    /// is pressed only for a display read off: one that is on, or that cannot
    /// be read, would be turned off by it.
    private mutating func restoreForegroundMedia() {
        guard case .foreground(.awake, .none) = run else { return }
        if screenTurnedOff {
            screenTurnedOff = false
            if env.displayActive == false { out.append(.pressPowerKey) }
        }
        openMicrophone()
    }

    /// Pauses the guest, or owes the quiesce while a resume is outstanding:
    /// nothing can be asked of a guest that is coming back, and the process
    /// stays scheduled (`mediaQuiesce`) until the quiesce is issued. `pause`
    /// is the Pause the quiesce stands for, which a return to the foreground
    /// finds still owed, with what was unpaid before it. Returns what is owed,
    /// to record in the state that follows.
    private mutating func suspend(
        reason: String, resuming: Int, wait: Bool = true, pause: OwedPause? = nil
    ) -> OwedQuiesce? {
        media.quiesced(at: now)
        let unpaidBefore = ledger.owed(for: media.session?.package)
        setClockPaused(true)
        guard resuming == 0 else {
            beginAssertion(.mediaQuiesce)
            return OwedQuiesce(reason: reason, pause: Self.either(pause, unpaidBefore))
        }
        ledger.discharge()
        emitQuiesce(reason: reason, wait: wait)
        return nil
    }

    private mutating func emitQuiesce(reason: String, wait: Bool) {
        out.append(.quiesce(reason: reason, wait: wait))
    }

    // MARK: A guest's run

    private mutating func guestDidStart() {
        let inFront: Bool
        let held: Bool
        switch run {
        case .noGuest(let front, let gpu), .terminated(let front, let gpu): (inFront, held) = (front, gpu)
        default: return
        }
        runGeneration += 1
        resumeFloor = resumeGeneration
        media.reset()
        personPaused = nil
        ledger.discharge()
        interruption = .none
        screenTurnedOff = false
        openMicrophone()
        if inFront { emitAudio(.front) }
        setClockPaused(false)
        run = .foreground(resume: .awake, space: .none)
        if inFront {
            if held { out.append(.releaseGPU) }
            return
        }
        // The application left while the guest was starting: nothing of it
        // existed to pause then, and the edge applies now.
        leaveForeground(resume: .awake, space: .none, gpuAlreadyHeld: held)
    }

    private mutating func guestDidEnd() {
        guard guestRunning else { return }
        let front = inForeground
        let held = gpuHeld
        let wasSpacePaused = isSpacePaused
        var hadMeasures = false
        if case .backgroundMedia = run { hadMeasures = true }
        for kind in TimerKind.allCases { cancelTimer(kind) }
        cancelInterruption()
        endAssertion(.mediaGrace)
        endAssertion(.mediaRemote)
        endAssertion(.mediaQuiesce)
        if hadMeasures { removeMeasures() }
        openMicrophone()
        screenTurnedOff = false
        emitAudio(.front)
        media.reset()
        personPaused = nil
        ledger.discharge()
        runGeneration += 1
        resumeFloor = resumeGeneration
        if wasSpacePaused {
            out.append(.endSpacePauser)
            setClockPaused(false)
        }
        // No guest is left to be found hibernated by a launch after this one.
        setMarker(false)
        run = .noGuest(inForeground: front, gpuHeld: held)
    }

    /// The guest restarted itself and its new kernel is up. Nothing the host
    /// knew of the old kernel's media holds: its session, its output and what
    /// waited for it are forgotten, and a guest kept running behind its screen
    /// needs fresh evidence within the grace period to be kept. What the
    /// policy applied belonged to the old kernel too: it is applied again.
    private mutating func guestDidRestart() {
        guard guestRunning else { return }
        runGeneration += 1
        cancelInterruption()
        media.reset()
        personPaused = nil
        ledger.discharge()
        switch run {
        case .foreground(.resuming(let inFlight, let generation, _), let space):
            run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
        case .backgroundMedia(let grace, let resuming):
            cancelTimer(.outputRecheck)
            applyMeasures()
            if microphoneClosed { out.append(.setMicClosed(true)) }
            enterRestartGrace(from: grace, resuming: resuming)
        case .backgroundWaking(let stage, _, _, let resuming):
            cancelTimer(.remoteStartWait)
            endAssertion(.mediaRemote)
            var outstanding = resuming
            if case .resuming = stage { outstanding += 1 }
            applyMeasures()
            if microphoneClosed { out.append(.setMicClosed(true)) }
            enterRestartGrace(from: .keeping, resuming: outstanding)
        case .backgroundPaused(let space, let resuming, var owedQuiesce?):
            // The Pause that the quiesce stood for was the old kernel's.
            owedQuiesce.pause = nil
            run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: owedQuiesce)
        default:
            break
        }
    }

    /// A restarted guest has nothing to show: the grace runs from the loss,
    /// which a period already running keeps, shortened to the plain length.
    private mutating func enterRestartGrace(from grace: Grace, resuming: Int) {
        switch grace {
        case .inGrace(let lossAt, let duration):
            run = .backgroundMedia(grace: .inGrace(lossAt: lossAt, duration: MediaRule.plainGrace), resuming: resuming)
            if duration != MediaRule.plainGrace { armTimer(.grace, after: lossAt + MediaRule.plainGrace - now) }
        case .keeping:
            beginAssertion(.mediaGrace)
            run = .backgroundMedia(grace: .inGrace(lossAt: now, duration: MediaRule.plainGrace), resuming: resuming)
            armTimer(.grace, after: MediaRule.plainGrace)
        }
    }

    // MARK: The edges

    private mutating func willResignActive() {
        guard case .foreground(_, .none) = run else { return }
        out.append(.flush(wait: false))
    }

    private mutating func didEnterBackground() {
        // A Play that an interruption's end left waiting for a resume or for
        // the settle belongs to that foreground: it does not outlive the edge.
        switch interruption {
        case .settlingBackground, .awaitingForegroundResume: cancelInterruption()
        case .none, .interrupted: break
        }
        switch run {
        case .noGuest(true, let held):
            run = .noGuest(inForeground: false, gpuHeld: held)
        case .foreground(let resume, let space):
            leaveForeground(resume: resume, space: space, gpuAlreadyHeld: false)
        default:
            break
        }
    }

    /// The edge of a guest that runs in front: keep it running behind the
    /// screen, pause it with its card kept, or pause it. The order is the
    /// keep-running job's: the bound on the hold is armed before anything can
    /// wait, Android's screen goes off before the hold lands (a screen that is
    /// drawing when it does leaves its threads waiting on a GPU that does not
    /// answer), and the guest's storage is written back last, inside the
    /// edge's budget. A Pause still owed from the foreground resume, and a
    /// route loss that nothing could end, refuse the keep: the guest is paused
    /// with the Pause carried to its quiesce.
    private mutating func leaveForeground(resume: Resume, space: SpaceState, gpuAlreadyHeld: Bool) {
        var resuming = 0
        var owed: OwedPause?
        if case .resuming(let inFlight, _, let pending) = resume { (resuming, owed) = (inFlight, pending) }
        if space == .none, env.mode == .media, owed == nil {
            // A route loss that nothing could end is not the media to keep.
            let lost = unpaidLossStands()
            var refused = false
            switch MediaRule.verdict(run: effectiveRun, state: media, now: now) {
            case .keep where !lost:
                emitAudio(.media)
                out.append(.armGPUHold(after: Self.gpuHoldBound))
                turnScreenOff()
                out.append(.holdGPU)
                out.append(.flush(wait: true))
                applyMeasures()
                closeMicrophone()
                run = .backgroundMedia(grace: .keeping, resuming: resuming)
                setMarker(true)
                // A stream that stopped just now is looked at again when its
                // sound window ends.
                syncRecheckTimer()
                return
            case .keep:
                refused = true
            case .refuse(.notPlaying), .refuse(.noSound), .refuse(.silent):
                refused = true
            default:
                break
            }
            if refused, media.cardIsKept(at: now) {
                out.append(.armGPUHold(after: Self.gpuHoldBound))
                turnScreenOff()
                out.append(.holdGPU)
                emitAudio(.paused)
                let pending = suspend(reason: "background", resuming: resuming)
                run = .backgroundPaused(space: .none, resuming: resuming, owedQuiesce: pending)
                setMarker(true)
                return
            }
        }
        if !gpuAlreadyHeld { out.append(.holdGPU) }
        emitAudio(.paused)
        var pending: OwedQuiesce?
        if space == .none {
            // The quiesce ends what plays, and so pays the Pause the guest
            // owed; if the person comes back before it is issued, that Pause
            // is owed again.
            pending = suspend(reason: "background", resuming: resuming, pause: owed)
        }
        run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: pending)
        setMarker(true)
    }

    /// Whether a route loss that was not paid still stands for the session
    /// that plays.
    private func unpaidLossStands() -> Bool {
        guard let session = media.session, session.isPlaying else { return false }
        return ledger.entries.contains { entry in
            entry.owed.origin == .routeLoss && entry.owed.target.package == session.package
                && entry.expires.map { now <= $0 } ?? true
        }
    }

    private mutating func turnScreenOff() {
        guard env.displayActive != false else { return }
        out.append(.pressPowerKey)
        screenTurnedOff = true
        out.append(.waitDisplayOff)
    }

    /// Returns to the foreground. The marker stays while the resume is under
    /// way: a guest whose hibernated RAM cannot be restored ends the process
    /// inside it, and the next launch should still say the guest restarted.
    /// What was owed to the media (a Pause, a quiesce, a queued command that
    /// ends playback) is owed in front too, and goes out when the resume
    /// returns.
    private mutating func willEnterForeground() {
        switch run {
        case .noGuest(false, let held):
            if held { out.append(.releaseGPU) }
            emitAudio(.front)
            run = .noGuest(inForeground: true, gpuHeld: false)
        case .backgroundMedia(_, let resuming):
            cancelTimer(.grace)
            cancelTimer(.outputRecheck)
            endAssertion(.mediaGrace)
            removeMeasures()
            emitAudio(.front)
            out.append(.releaseGPU)
            returnToForeground(resuming: resuming, owed: nil)
        case .backgroundWaking(let stage, _, _, let resuming):
            cancelTimer(.remoteStartWait)
            endAssertion(.mediaRemote)
            emitAudio(.front)
            out.append(.releaseGPU)
            var outstanding = resuming
            var owed: OwedPause?
            if case .resuming(_, let queue, _, let cancelled) = stage {
                outstanding += 1
                // What the person or the route ended while the guest woke is
                // still to be ended once it is back, whether the wake was
                // ended or the Pause waited in its queue.
                owed = Self.either(cancelled?.pause, queuedEnd(queue))
            }
            returnToForeground(resuming: outstanding, owed: owed)
        case .backgroundPaused(let space, let resuming, let owedQuiesce):
            var settling: Recovery?
            if case .settlingBackground(let recovery) = interruption {
                cancelTimer(.interruptionSettle)
                interruption = .none
                // The same check as the timer's: a recovery that waited too
                // long, or for a card that is gone, plays nothing.
                if space == .none, recoveryStands(recovery), media.cardIsKept(at: now) { settling = recovery }
            }
            emitAudio(.front)
            out.append(.releaseGPU)
            if space == .none {
                var generation = resumeGeneration
                var outstanding = resuming
                var owedPause: OwedPause?
                if let owedQuiesce {
                    // The guest was never suspended: the resume it waits for
                    // is the only one needed, and what the quiesce stood for
                    // is a Pause that is still owed.
                    owedPause = owedQuiesce.pause
                    endAssertion(.mediaQuiesce)
                } else {
                    resumeGeneration += 1
                    generation = resumeGeneration
                    outstanding += 1
                    out.append(.resumeGuest(generation: generation))
                }
                run = .foreground(resume: .resuming(inFlight: outstanding, generation: generation, owed: owedPause), space: .none)
                if let settling { interruption = .awaitingForegroundResume(settling, generation: generation) }
            } else {
                if resuming == 0 { setMarker(false) }
                run = .foreground(
                    resume: resuming > 0
                        ? .resuming(inFlight: resuming, generation: resumeGeneration, owed: nil) : .awake,
                    space: .paused)
            }
        case .foreground, .noGuest(true, _), .terminated:
            break
        }
    }

    /// Whether the end of an interruption is recent enough, and of this run,
    /// to play the session again.
    private func recoveryStands(_ recovery: Recovery) -> Bool {
        recovery.target.run == runGeneration && now - recovery.endedAt <= Self.recoveryAge
    }

    /// The guest ran behind the edge: it is back in front as soon as the
    /// resumes still outstanding return.
    private mutating func returnToForeground(resuming: Int, owed: OwedPause?) {
        if resuming > 0 {
            run = .foreground(resume: .resuming(inFlight: resuming, generation: resumeGeneration, owed: owed), space: .none)
        } else {
            run = .foreground(resume: .awake, space: .none)
            restoreForegroundMedia()
            setMarker(false)
        }
    }

    private mutating func willTerminate() {
        setMarker(false)
        for kind in TimerKind.allCases { cancelTimer(kind) }
        cancelInterruption()
        let front = inForeground
        let held = gpuHeld
        switch run {
        case .foreground(_, .none):
            media.quiesced(at: now)
            emitQuiesce(reason: "terminating", wait: true)
            setClockPaused(true)
        case .backgroundMedia:
            removeMeasures()
            media.quiesced(at: now)
            emitQuiesce(reason: "terminating", wait: true)
            setClockPaused(true)
        case .backgroundWaking:
            media.quiesced(at: now)
            emitQuiesce(reason: "terminating", wait: true)
            setClockPaused(true)
        case .backgroundPaused(.none, _, let owed) where owed != nil:
            // The quiesce that waited for a resume cannot wait any longer.
            emitQuiesce(reason: "terminating", wait: true)
        case .foreground(_, .paused), .backgroundPaused(.paused, _, _):
            // The pause ends with the guest it held.
            out.append(.endSpacePauser)
        case .noGuest, .backgroundPaused, .terminated:
            break
        }
        endAssertion(.mediaGrace)
        endAssertion(.mediaRemote)
        endAssertion(.mediaQuiesce)
        ledger.discharge()
        run = .terminated(inForeground: front, gpuHeld: held)
    }

    // MARK: A resume returns

    private mutating func resumeCompleted(_ generation: Int) {
        guard generation > resumeFloor else { return }
        switch run {
        case .foreground(.resuming(let inFlight, let latest, let owed), let space):
            let remaining = max(inFlight - 1, 0)
            guard remaining == 0 else {
                run = .foreground(resume: .resuming(inFlight: remaining, generation: latest, owed: owed), space: space)
                return
            }
            run = .foreground(resume: .awake, space: space)
            if space == .none { setClockPaused(false) }
            setMarker(false)
            if space == .none { settleAfterForegroundResume(latest: latest, owed: owed) }
            if space == .none { restoreForegroundMedia() }
        case .backgroundWaking(.resuming(let startedEarly, let queue, let autoPlay, let cancelled), let origin, let wake, let resuming):
            guard generation == wake else {
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: startedEarly, queue: queue, autoPlay: autoPlay, cancelled: cancelled),
                    origin: origin, generation: wake, resuming: max(resuming - 1, 0))
                return
            }
            if resuming == 0 { setClockPaused(false) }
            run = .backgroundWaking(stage: .waitingForOutput, origin: origin, generation: wake, resuming: resuming)
            if let cancelled {
                // Only the session that was ended is ended again: another
                // that plays now is none of this wake's business.
                if let pause = cancelled.pause, pause.target.run == runGeneration, let session = media.session,
                   session.package == pause.target.package, startedEarly || media.isActive(at: now) {
                    deliver(pause, to: session)
                }
                quiesceFromWaking(reason: "media did not start", pause: cancelled.pause)
                return
            }
            if let autoPlay, recoveryStands(autoPlay), media.cardIsKept(at: now) {
                send(.play, to: autoPlay.target.package)
            }
            for queued in queue {
                // A Pause or Stop that the session does not offer yet is
                // still the person's: it stands unpaid until it can go out.
                if !send(queued.command, to: queued.package), queued.command == .pause || queued.command == .stop,
                   media.session?.package == queued.package {
                    let owed = OwedPause(
                        target: Target(package: queued.package, run: runGeneration), origin: .person,
                        ending: queued.command == .stop ? .stop : .pause)
                    ledger.owe(owed, at: now)
                }
            }
            if startedEarly { promoteWakingToMedia() } else { armTimer(.remoteStartWait, after: Self.remoteStartWait) }
        case .backgroundPaused(let space, let resuming, let owedQuiesce):
            let remaining = max(resuming - 1, 0)
            var pending = owedQuiesce
            if remaining == 0, let owedQuiesce {
                emitOwedQuiesce(owedQuiesce)
                pending = nil
            }
            run = .backgroundPaused(space: space, resuming: remaining, owedQuiesce: pending)
        case .backgroundMedia(let grace, let resuming):
            let remaining = max(resuming - 1, 0)
            run = .backgroundMedia(grace: grace, resuming: remaining)
            if remaining == 0 { setClockPaused(false) }
        case .backgroundWaking(.waitingForOutput, let origin, let wake, let resuming):
            let remaining = max(resuming - 1, 0)
            run = .backgroundWaking(stage: .waitingForOutput, origin: origin, generation: wake, resuming: remaining)
            if remaining == 0 { setClockPaused(false) }
        default:
            break
        }
    }

    private mutating func emitOwedQuiesce(_ owed: OwedQuiesce) {
        emitQuiesce(reason: owed.reason, wait: true)
        endAssertion(.mediaQuiesce)
    }

    /// The last foreground resume returned: what the guest owed goes out, and
    /// the Play that an interruption's end waited for if this is the resume it
    /// waited for.
    private mutating func settleAfterForegroundResume(latest: Int, owed: OwedPause?) {
        var paused = false
        if let owed, owed.target.run == runGeneration, let session = media.session,
           session.package == owed.target.package, session.isPlaying || owed.origin == .person {
            switch owed.origin {
            case .interruption, .person, .routeLoss:
                paused = deliver(owed, to: session)
            }
            // What the session offers no way to end stands unpaid.
            if !paused { ledger.owe(owed, at: now) }
        }
        switch interruption {
        case .awaitingForegroundResume(let recovery, let expected):
            interruption = .none
            // Only a Pause that went out was this interruption's: an end that
            // paused nothing plays nothing. A recovery that waited too long,
            // or for a card that is gone, plays nothing either.
            let paidIfOwed = owed?.origin != .interruption || paused
            if expected == latest, paidIfOwed, recoveryStands(recovery), media.cardIsKept(at: now) {
                send(.play, to: recovery.target.package)
            }
        case .interrupted:
            // The interruption is still under way. If it owed the Pause and
            // none went out (the session no longer plays), it paused nothing
            // and its end plays nothing.
            if let owed, owed.origin == .interruption, !paused { interruption = .none }
        case .none, .settlingBackground:
            break
        }
    }

    // MARK: Android's media

    private mutating func mediaSessionDidChange(_ session: MediaSession?, _ uptimeMs: Int64?, _ guestRun: Int) {
        guard guestRunning else { return }
        // A frame read of an earlier guest run says nothing of this one.
        guard guestRun == runGeneration else { return }
        let oldPlaying = media.session?.isPlaying ?? false
        media.update(session: session, uptimeMs: uptimeMs, guestLive: guestLiveForAudio, at: now)
        let package = session?.package
        let playsAfresh = !oldPlaying && (session?.isPlaying ?? false)
        if let paused = personPaused, package != paused || playsAfresh { personPaused = nil }
        ledger.cancel(selected: package, playing: session?.isPlaying == true, playsAfresh: playsAfresh)
        switch interruption {
        case .interrupted(let target):
            if package != target.package || playsAfresh { interruption = .none }
        case .settlingBackground(let recovery), .awaitingForegroundResume(let recovery, _):
            if package != recovery.target.package || playsAfresh { cancelInterruption() }
        case .none:
            break
        }
        // What was owed to a session is not owed to another, nor to one that
        // plays afresh, nor to one that Android says no longer plays.
        switch run {
        case .foreground(.resuming(let inFlight, let generation, let owed?), let space):
            if package != owed.target.package || playsAfresh || session?.isPlaying != true {
                run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
                // An interruption whose Pause Android did without paused
                // nothing, and its end plays nothing.
                if owed.origin == .interruption, case .interrupted = interruption { interruption = .none }
            }
        case .backgroundPaused(let space, let resuming, var owedQuiesce?):
            if let pause = owedQuiesce.pause, package != pause.target.package || playsAfresh || session?.isPlaying != true {
                owedQuiesce.pause = nil
                run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: owedQuiesce)
                if pause.origin == .interruption, case .interrupted = interruption { interruption = .none }
            }
        case .backgroundWaking(.resuming(let startedEarly, var queue, var autoPlay, var cancelled), let origin, let wake, let resuming):
            // The Play that waits in the wake is for the session that was
            // interrupted, and is dropped when another is selected. A Pause or
            // Stop that waits is done when Android says the session no longer
            // plays, and is not for a playback that began after it was asked.
            if let play = autoPlay, package != play.target.package || playsAfresh { autoPlay = nil }
            if session?.isPlaying != true || playsAfresh {
                queue.removeAll { $0.command == .pause || $0.command == .stop }
                if cancelled?.pause != nil { cancelled = Cancelled(pause: nil) }
            }
            let idle = queue.isEmpty && cancelled == nil && autoPlay == nil
            run = .backgroundWaking(
                stage: .resuming(
                    startedEarly: startedEarly, queue: queue, autoPlay: autoPlay,
                    cancelled: idle ? Cancelled(pause: nil) : cancelled),
                origin: origin, generation: wake, resuming: resuming)
        default:
            break
        }
        syncBackgroundMedia()
    }

    /// What is unpaid is paid as soon as the guest can be asked and the session
    /// offers a way: after any input, whatever it was.
    private mutating func payLedger() {
        ledger.expire(at: now)
        guard guestCanBeAsked, let session = media.session else { return }
        for entry in ledger.entries
        where entry.owed.target.package == session.package && entry.owed.target.run == runGeneration
            && (session.isPlaying || entry.owed.origin == .person) {
            deliver(entry.owed, to: session)
        }
    }

    private mutating func audioEvent(_ event: AudioEvent) {
        guard guestRunning else { return }
        let wasActive = media.isActive(at: now)
        let before = media.output.stream
        media.apply(event, guestLive: guestLiveForAudio, at: now)
        switch event {
        case .outputStarted:
            if before != .running, !media.output.silent, case .interrupted = interruption { interruption = .none }
            switch run {
            case .backgroundWaking(.resuming(_, let queue, let autoPlay, let cancelled), let origin, let wake, let resuming):
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: true, queue: queue, autoPlay: autoPlay, cancelled: cancelled),
                    origin: origin, generation: wake, resuming: resuming)
            case .backgroundWaking(.waitingForOutput, _, _, _):
                promoteWakingToMedia()
            default:
                break
            }
        case .interruptionBegan: interruptionBegan(wasActive: wasActive)
        case .interruptionEnded(let shouldResume): interruptionEnded(shouldResume: shouldResume)
        case .routeLost: routeLost(wasActive: wasActive)
        case .outputStopped, .outputReleased, .silence, .sound: break
        }
        syncBackgroundMedia()
    }

    // MARK: A command from the lock screen

    /// It reaches the session the card names, and only if the session offers
    /// it. A command to a guest paused behind the edge resumes the guest
    /// first; a pause or a stop to one that is paused is already done. A
    /// command that waits for the resume is queued, and a Pause or Stop of the
    /// person cancels every recovery that was waiting; one that does not fit
    /// replaces the oldest.
    private mutating func remoteCommand(_ command: RemoteCommand) {
        guard guestRunning else { return }
        let ends = command == .pause || command == .stop
            || (command == .togglePlayPause && NowPlayingPlan.op(for: .togglePlayPause, state: media, now: now) == .pause)
        // A toggle of what plays asks for a pause, offered or not; only a
        // toggle of what does not play asks for a Play.
        let plays = command == .play || (command == .togglePlayPause && !media.isPlayingNow(at: now))
        // A command that waits is what the person meant when they gave it: a
        // toggle then is a Play or a Pause, whatever plays when it goes out.
        let asked: RemoteCommand = command == .togglePlayPause ? (ends ? .pause : .play) : command
        if ends {
            // Whoever pauses or stops the media has said it stays so: no Play
            // that an interruption's end has waiting is sent after it, in any
            // state, and an interruption that begins next does not make the
            // pause its own. What the person asked for is owed to the session
            // until it is done.
            let session = media.session
            if let session { personPaused = session.package }
            cancelInterruption()
            let owed = session.map {
                OwedPause(
                    target: Target(package: $0.package, run: runGeneration), origin: .person,
                    ending: command == .stop ? .stop : .pause)
            }
            let offered = env.mode.passesMediaThrough && effectiveRun.allowsMedia
                && NowPlayingPlan.op(for: command, state: media, now: now) != nil
            if endedByPerson(session, asked, owed, offered: offered) { return }
        } else if command == .togglePlayPause && !plays {
            // A toggle of what plays asks for a pause that the session does
            // not offer: it cancels what waited for the media to play, and
            // pauses nothing.
            cancelInterruption()
        } else if plays {
            cancelInterruption()
            personPaused = nil
            ledger.discharge()
            // A later Play supersedes what was owed to the pause before it.
            switch run {
            case .foreground(.resuming(let inFlight, let generation, _?), let space):
                run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
            case .backgroundPaused(let space, let resuming, var owedQuiesce?) where owedQuiesce.pause != nil:
                owedQuiesce.pause = nil
                run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: owedQuiesce)
            case .backgroundWaking(.resuming(let startedEarly, var queue, let autoPlay, var cancelled), let origin, let wake, let resuming):
                // The Pause or Stop that waited in the wake is not the last
                // word, whatever the setting does with the Play itself.
                queue.removeAll { $0.command == .pause || $0.command == .stop }
                if cancelled?.pause != nil { cancelled = Cancelled(pause: nil) }
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: startedEarly, queue: queue, autoPlay: autoPlay, cancelled: cancelled),
                    origin: origin, generation: wake, resuming: resuming)
            default:
                break
            }
        }
        guard env.mode.passesMediaThrough, let session = media.session else { return }
        switch run {
        case .foreground(.awake, .none), .backgroundMedia:
            send(command, to: session.package)
        case .backgroundWaking(.resuming(let startedEarly, var queue, var autoPlay, var cancelled), let origin, let wake, let resuming):
            // A wake that was ended takes nothing more, but a Play brings it back.
            if cancelled != nil, !plays { return }
            if plays {
                // What the person asks last stands: the Pause or Stop before
                // it is not sent, and the Play that an interruption's end had
                // waiting is the person's now.
                autoPlay = nil
                cancelled = nil
                queue.removeAll { $0.command == .pause || $0.command == .stop }
            }
            if queue.count + (autoPlay == nil ? 0 : 1) < Self.queuedCommandLimit {
                queue.append(PendingCommand(command: asked, package: session.package))
            }
            run = .backgroundWaking(
                stage: .resuming(startedEarly: startedEarly, queue: queue, autoPlay: autoPlay, cancelled: cancelled),
                origin: origin, generation: wake, resuming: resuming)
        case .backgroundWaking(.waitingForOutput, _, _, _):
            send(command, to: session.package)
        case .backgroundPaused(.none, let resuming, nil) where resuming == 0:
            startBackgroundWake(
                origin: .user, queue: [PendingCommand(command: asked, package: session.package)], autoPlay: nil)
        default:
            break
        }
    }

    /// Whether `command` is neither a Play nor a Pause or Stop: what a later
    /// Pause leaves queued ahead of it.
    private static func isNeitherPlayNorEnd(_ command: RemoteCommand) -> Bool {
        switch command {
        case .play, .togglePlayPause, .pause, .stop: false
        default: true
        }
    }

    /// The person paused or stopped. Where the guest cannot be asked the end is
    /// owed to the session, or the guest is quiesced; returns whether that
    /// settled the command (the rest of its handling is for a guest that can be
    /// asked).
    private mutating func endedByPerson(
        _ session: MediaSession?, _ command: RemoteCommand, _ owed: OwedPause?, offered: Bool
    ) -> Bool {
        switch run {
        case .foreground(.resuming(let inFlight, let generation, let previous), .none):
            guard offered, let owed else { return false }
            run = .foreground(
                resume: .resuming(inFlight: inFlight, generation: generation, owed: previous.map { $0.merged(with: owed) } ?? owed),
                space: .none)
            return true
        case .backgroundMedia(_, let resuming) where resuming > 0:
            guard offered, let owed else { return false }
            quiesceFromMedia(reason: "media paused", pause: owed)
            return true
        case .backgroundWaking(.resuming(let startedEarly, let queue, _, _), let origin, let wake, let resuming):
            // What was asked before it still goes out, and the Pause or Stop
            // goes out behind it; with nothing before it, or no room, the
            // wake is ended and the completion pauses the guest.
            let remaining = queue.filter { Self.isNeitherPlayNorEnd($0.command) }
            var next = remaining
            var cancelled: Cancelled?
            if let session, !remaining.isEmpty {
                // With no room the oldest gives way: the Pause is never lost.
                // A setting that passes no media owes the session nothing, and
                // a session that offers no way to end it is owed nothing.
                if offered {
                    next = Array(remaining.suffix(Self.queuedCommandLimit - 1))
                    next.append(PendingCommand(command: command, package: session.package))
                }
            } else {
                next = []
                cancelled = Cancelled(pause: offered ? owed : nil)
            }
            run = .backgroundWaking(
                stage: .resuming(startedEarly: startedEarly, queue: next, autoPlay: nil, cancelled: cancelled),
                origin: origin, generation: wake, resuming: resuming)
            return true
        case .backgroundWaking(.waitingForOutput, _, _, _):
            if let session { send(command, to: session.package) }
            quiesceFromWaking(reason: "media did not start", pause: offered ? owed : nil)
            return true
        default:
            return false
        }
    }

    // MARK: Timers

    private mutating func timerFired(_ kind: TimerKind, _ token: Int) {
        guard armedTimers[kind] == token else { return }
        armedTimers.removeValue(forKey: kind)
        switch kind {
        case .outputRecheck:
            syncBackgroundMedia()
        case .grace:
            guard case .backgroundMedia(.inGrace, let resuming) = run else { return }
            if MediaRule.verdict(run: effectiveRun, state: media, now: now).keeps {
                endAssertion(.mediaGrace)
                run = .backgroundMedia(grace: .keeping, resuming: resuming)
                syncRecheckTimer()
                return
            }
            quiesceFromMedia(reason: "media ended")
        case .interruptionSettle:
            guard case .settlingBackground(let recovery) = interruption else { return }
            interruption = .none
            guard recoveryStands(recovery) else { return }
            startBackgroundWake(origin: .interruption(package: recovery.target.package), queue: [], autoPlay: recovery)
        case .remoteStartWait:
            guard case .backgroundWaking(.waitingForOutput, _, _, _) = run else { return }
            quiesceFromWaking(reason: "media did not start")
        }
    }

    // MARK: A space pause

    private mutating func beginSpacePause() {
        switch run {
        case .foreground(let resume, .none):
            cancelInterruption()
            ledger.discharge()
            out.append(.beginSpacePauser)
            media.quiesced(at: now)
            setClockPaused(true)
            var kept = resume
            if case .resuming(let inFlight, let generation, _) = resume {
                kept = .resuming(inFlight: inFlight, generation: generation, owed: nil)
            }
            run = .foreground(resume: kept, space: .paused)
        case .backgroundMedia(_, let resuming):
            cancelTimer(.grace)
            cancelTimer(.outputRecheck)
            endAssertion(.mediaGrace)
            cancelInterruption()
            ledger.discharge()
            removeMeasures()
            emitAudio(.paused)
            out.append(.beginSpacePauser)
            media.quiesced(at: now)
            setClockPaused(true)
            run = .backgroundPaused(space: .paused, resuming: resuming, owedQuiesce: nil)
        case .backgroundWaking(let stage, _, _, let resuming):
            cancelTimer(.remoteStartWait)
            endAssertion(.mediaRemote)
            cancelInterruption()
            ledger.discharge()
            emitAudio(.paused)
            out.append(.beginSpacePauser)
            media.quiesced(at: now)
            setClockPaused(true)
            var outstanding = resuming
            if case .resuming = stage { outstanding += 1 }
            run = .backgroundPaused(space: .paused, resuming: outstanding, owedQuiesce: nil)
        default:
            break
        }
    }

    /// The suspension of a space pause did not hold: the guest runs, and no
    /// longer counts as paused, so that the next edge treats it as any
    /// running guest.
    private mutating func spacePauseRunning() {
        switch run {
        case .foreground(let resume, .paused):
            run = .foreground(resume: resume, space: .none)
            if case .awake = resume {
                setClockPaused(false)
                restoreForegroundMedia()
            }
        case .backgroundPaused(.paused, let resuming, _):
            media.quiesced(at: now)
            let pending = suspend(reason: "background", resuming: resuming, wait: false)
            run = .backgroundPaused(space: .none, resuming: resuming, owedQuiesce: pending)
        default:
            break
        }
    }

    private mutating func resumeFromSpacePause() {
        guard canResumeFromSpacePause, case .foreground(let resume, .paused) = run else { return }
        var existing = 0
        if case .resuming(let inFlight, _, _) = resume { existing = inFlight }
        resumeGeneration += 1
        out.append(.resumeSpacePauser(generation: resumeGeneration))
        run = .foreground(
            resume: .resuming(inFlight: existing + 1, generation: resumeGeneration, owed: nil), space: .none)
    }

    /// The pauser's retry wakes the guest before it suspends it again. The
    /// wake is a resume like another, and counts toward the bound; with no
    /// room for it the retry is refused, and the pause gives up.
    private mutating func spaceRetryWake() {
        guard canWakeForSpaceRetry else { return }
        resumeGeneration += 1
        out.append(.wakeForSpaceRetry(generation: resumeGeneration))
        switch run {
        case .foreground(let resume, .paused):
            var existing = 0
            if case .resuming(let inFlight, _, _) = resume { existing = inFlight }
            run = .foreground(
                resume: .resuming(inFlight: existing + 1, generation: resumeGeneration, owed: nil), space: .paused)
        case .backgroundPaused(.paused, let resuming, let owedQuiesce):
            run = .backgroundPaused(space: .paused, resuming: resuming + 1, owedQuiesce: owedQuiesce)
        default:
            break
        }
    }

    // MARK: Interruptions

    /// Another app, a call or Siri took the audio session. If Android's media
    /// plays, it is paused: in front by asking Android, and behind the edge by
    /// pausing the guest at once, under an assertion, because iOS suspends an
    /// interrupted background audio app and a guest must not freeze
    /// mid-write. Each beginning decides afresh whether its end may play the
    /// session again, except one that overtakes an end still waiting, which
    /// inherits it. An interruption makes the pause its own only when the
    /// media played on current evidence, the person had not paused it, no
    /// route loss was already ending it, and the Pause really went out (or
    /// the guest was quiesced).
    private mutating func interruptionBegan(wasActive: Bool) {
        var overtaken: Target?
        switch interruption {
        case .settlingBackground(let recovery):
            cancelTimer(.interruptionSettle)
            overtaken = recovery.target
        case .awaitingForegroundResume(let recovery, _):
            overtaken = recovery.target
        case .none, .interrupted:
            break
        }
        interruption = .none
        let session = media.session
        let authorised = wasActive && session != nil && session!.package != personPaused
        // The Pause the interruption makes owed where the guest cannot be
        // asked: it is the interruption's whoever paused before it (the end
        // of the interruption drops it unsent), and its recovery is armed
        // only if the session was the media's to resume.
        var owedPause: OwedPause?
        if wasActive, let session, env.mode.passesMediaThrough, effectiveRun.allowsMedia, offers(.pause) {
            owedPause = OwedPause(
                target: Target(package: session.package, run: runGeneration), origin: .interruption, ending: .pause)
        }
        switch run {
        case .foreground(.awake, .none):
            if wasActive, let session, send(.pause, to: session.package), authorised {
                interruption = .interrupted(Target(package: session.package, run: runGeneration))
            } else if let overtaken {
                interruption = .interrupted(overtaken)
            }
        case .foreground(.resuming(let inFlight, let generation, let previous), .none):
            var owed = previous
            if let owedPause {
                // What was owed to the session stays one Pause; the person's
                // or the route's claim keeps its name, and no recovery is
                // armed under it.
                owed = previous.map { $0.merged(with: owedPause) } ?? owedPause
                if authorised, owed?.origin == .interruption { interruption = .interrupted(owedPause.target) }
            } else if let overtaken {
                interruption = .interrupted(overtaken)
            }
            run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: owed), space: .none)
        case .backgroundMedia:
            var armed: Target?
            if wasActive, let session, env.mode.passesMediaThrough {
                send(.pause, to: session.package)
                if authorised { armed = Target(package: session.package, run: runGeneration) }
            }
            quiesceFromMedia(reason: "interruption", pause: owedPause, guarded: true)
            interruption = armed.map(Interruption.interrupted) ?? overtaken.map(Interruption.interrupted) ?? .none
        case .backgroundWaking(let stage, let origin, _, _):
            var armed: Target?
            switch stage {
            case .resuming(_, let queue, let autoPlay, let cancelled):
                if cancelled == nil {
                    if let autoPlay {
                        armed = autoPlay.target
                    } else if let play = queue.first(where: { $0.command == .play || $0.command == .togglePlayPause }) {
                        armed = Target(package: play.package, run: runGeneration)
                    }
                }
            case .waitingForOutput:
                if let session, env.mode.passesMediaThrough {
                    var woken = false
                    if case .interruption(let package) = origin { woken = package == session.package }
                    if wasActive || woken {
                        send(.pause, to: session.package)
                        if session.package != personPaused { armed = Target(package: session.package, run: runGeneration) }
                    }
                }
            }
            cancelTimer(.remoteStartWait)
            quiesceFromWaking(reason: "interruption", pause: owedPause, guarded: true)
            interruption = armed.map(Interruption.interrupted) ?? overtaken.map(Interruption.interrupted) ?? .none
        case .backgroundPaused, .foreground, .noGuest, .terminated:
            if let overtaken { interruption = .interrupted(overtaken) }
        }
    }

    /// The interruption ended. Media that it paused plays again when iOS says
    /// it should: at once in front, and behind the edge by waking the guest
    /// first, as a remote Play does, after a short wait for another
    /// interruption that may follow at once. The Play needs the Pause that
    /// this interruption really sent, a recovery that is recent and a card
    /// that is still kept.
    private mutating func interruptionEnded(shouldResume: Bool) {
        // An end that advises to resume pays nothing that is still owed.
        let unsent = shouldResume && dropOwedInterruptionPause()
        guard case .interrupted(let target) = interruption else {
            if !shouldResume {
                switch interruption {
                case .settlingBackground, .awaitingForegroundResume: cancelInterruption()
                case .none, .interrupted: break
                }
                // The Play that waits in a wake for it is no longer wanted.
                if case .backgroundWaking(.resuming(let early, let queue, .some, let cancelled), let origin, let wake, let resuming) = run {
                    let idle = queue.isEmpty && cancelled == nil
                    run = .backgroundWaking(
                        stage: .resuming(startedEarly: early, queue: queue, autoPlay: nil, cancelled: idle ? Cancelled(pause: nil) : cancelled),
                        origin: origin, generation: wake, resuming: resuming)
                }
            }
            return
        }
        guard shouldResume, target.run == runGeneration, !unsent else {
            interruption = .none
            return
        }
        let recovery = Recovery(target: target, endedAt: now)
        switch run {
        case .foreground(.awake, .none), .backgroundMedia:
            interruption = .none
            send(.play, to: target.package)
        case .foreground(.resuming(_, let generation, _), .none):
            interruption = .awaitingForegroundResume(recovery, generation: generation)
        case .backgroundPaused(.none, _, _):
            guard env.mode == .media else {
                interruption = .none
                return
            }
            interruption = .settlingBackground(recovery)
            armTimer(.interruptionSettle, after: Self.interruptionSettle)
        default:
            interruption = .none
        }
    }

    /// An interruption that ends advising to resume, before the Pause it owed
    /// was sent, never paused anything: the Pause is not sent and nothing
    /// plays again. Returns whether it was owed.
    private mutating func dropOwedInterruptionPause() -> Bool {
        switch run {
        case .foreground(.resuming(let inFlight, let generation, let owed?), let space) where owed.origin == .interruption:
            run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
            return true
        case .backgroundPaused(let space, let resuming, var owedQuiesce?) where owedQuiesce.pause?.origin == .interruption:
            owedQuiesce.pause = nil
            run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: owedQuiesce)
            return true
        default:
            // A Pause that the session could not be asked for yet is no more
            // sent than one that waits for a resume.
            return ledger.dropInterruption()
        }
    }

    /// Headphones gone: the iOS convention is to pause, and nothing plays by
    /// itself afterwards. The playback ends whatever the session offers: Pause,
    /// else Stop, else the guest behind the edge is quiesced.
    private mutating func routeLost(wasActive: Bool) {
        cancelInterruption()
        let session = media.session
        // The playback the route ended is not an interruption's to replay.
        if wasActive, let session { personPaused = session.package }
        let owed = (wasActive ? session : nil).map {
            OwedPause(
                target: Target(package: $0.package, run: runGeneration), origin: .routeLoss, ending: .pauseElseStop)
        }
        switch run {
        case .foreground(.awake, .none):
            if wasActive, let session, let owed, !endPlayback(of: session), env.mode.passesMediaThrough,
               effectiveRun.allowsMedia {
                // Nothing could end it: it stands for the next edge.
                ledger.owe(owed, at: now, expires: now + Self.carriedLossBound)
            }
        case .backgroundMedia:
            if wasActive, let session, !endPlayback(of: session) {
                quiesceFromMedia(reason: "route lost", pause: owed)
            }
        case .foreground(.resuming(let inFlight, let generation, let previous), .none):
            if let owed, env.mode.passesMediaThrough {
                if offers(.pause) || offers(.stop) {
                    run = .foreground(
                        resume: .resuming(inFlight: inFlight, generation: generation, owed: previous.map { $0.merged(with: owed) } ?? owed),
                        space: .none)
                } else {
                    // Nothing can end it: it stands for the next edge. What
                    // was owed before stays owed.
                    ledger.owe(owed, at: now, expires: now + Self.carriedLossBound)
                }
            }
        case .backgroundWaking(.resuming(let startedEarly, let queue, _, let cancelled), let origin, let wake, let resuming):
            if startedEarly || wasActive {
                // Audio already started or buffers: the completion pauses it
                // and quiesces the guest.
                run = .backgroundWaking(
                    stage: .resuming(
                        startedEarly: startedEarly, queue: [], autoPlay: nil,
                        cancelled: Cancelled(pause: Self.either(cancelled?.pause, Self.either(queuedEnd(queue), owed)))),
                    origin: origin, generation: wake, resuming: resuming)
            } else {
                let remaining = queue.filter { $0.command != .play && $0.command != .togglePlayPause }
                run = .backgroundWaking(
                    stage: .resuming(
                        startedEarly: false, queue: remaining, autoPlay: nil,
                        cancelled: remaining.isEmpty ? (cancelled ?? Cancelled(pause: nil)) : cancelled),
                    origin: origin, generation: wake, resuming: resuming)
            }
        case .backgroundWaking(.waitingForOutput, _, _, _):
            if wasActive, let session { endPlayback(of: session) }
            quiesceFromWaking(reason: "media did not start", pause: owed)
        default:
            break
        }
    }

    /// Ends the playback of `session` as far as the session lets the host:
    /// Pause if it offers it, else Stop. Returns whether a command went out.
    private mutating func endPlayback(of session: MediaSession) -> Bool {
        send(.pause, to: session.package) || send(.stop, to: session.package)
    }

    /// What is owed to one session is one Pause: whichever of two obligations
    /// there are, or both merged.
    private static func either(_ first: OwedPause?, _ second: OwedPause?) -> OwedPause? {
        guard let first else { return second }
        guard let second else { return first }
        return first.merged(with: second)
    }

    /// The Pause or Stop that the person asked while the guest woke, still
    /// waiting in the queue behind what was asked before it.
    private func queuedEnd(_ queue: [PendingCommand]) -> OwedPause? {
        guard let end = queue.last(where: { $0.command == .pause || $0.command == .stop }) else { return nil }
        return OwedPause(
            target: Target(package: end.package, run: runGeneration), origin: .person,
            ending: end.command == .stop ? .stop : .pause)
    }

    /// Sends what an owed Pause asks, to the session it was owed to.
    @discardableResult
    private mutating func deliver(_ owed: OwedPause, to session: MediaSession) -> Bool {
        switch owed.ending {
        case .pause: send(.pause, to: session.package)
        case .stop: send(.stop, to: session.package)
        case .pauseElseStop: send(.pause, to: session.package) || send(.stop, to: session.package)
        case .stopElsePause: send(.stop, to: session.package) || send(.pause, to: session.package)
        }
    }

    /// Whether the session offers what `command` asks.
    private func offers(_ command: RemoteCommand) -> Bool {
        NowPlayingPlan.op(for: command, state: media, now: now) != nil
    }

    // MARK: Behind the edge

    /// A command or an interruption's end wakes the guest paused behind the
    /// edge: the sink claims the audio session first, the guest resumes under
    /// an assertion, what waits goes out, and the output has `remoteStartWait`
    /// to start.
    private mutating func startBackgroundWake(origin: WakeOrigin, queue: [PendingCommand], autoPlay: Recovery?) {
        guard case .backgroundPaused(.none, 0, nil) = run,
              env.mode == .media, effectiveRun.allowsMedia, media.cardIsKept(at: now),
              let session = media.session
        else { return }
        let trigger: RemoteCommand
        if let autoPlay {
            guard autoPlay.target.run == runGeneration, autoPlay.target.package == session.package else { return }
            trigger = .play
        } else if let first = queue.first {
            guard first.package == session.package else { return }
            trigger = first.command
        } else {
            return
        }
        guard let op = NowPlayingPlan.op(for: trigger, state: media, now: now), op != .pause, op != .stop else { return }
        cancelInterruption()
        resumeGeneration += 1
        let generation = resumeGeneration
        beginAssertion(.mediaRemote)
        emitAudio(.media)
        closeMicrophone()
        out.append(.resumeGuest(generation: generation))
        run = .backgroundWaking(
            stage: .resuming(startedEarly: false, queue: queue, autoPlay: autoPlay, cancelled: nil),
            origin: origin, generation: generation, resuming: 0)
    }

    private mutating func promoteWakingToMedia() {
        guard case .backgroundWaking(_, _, _, let resuming) = run else { return }
        cancelTimer(.remoteStartWait)
        endAssertion(.mediaRemote)
        applyMeasures()
        run = .backgroundMedia(grace: .keeping, resuming: resuming)
        syncBackgroundMedia()
    }

    /// Asks the guest nothing more and pauses it, with the whole of the edge's
    /// budget from now.
    private mutating func quiesceFromMedia(reason: String, pause: OwedPause? = nil, guarded: Bool = false) {
        guard case .backgroundMedia(_, let outstanding) = run else { return }
        // The process stays scheduled across a quiesce that an interruption
        // asks for: iOS may suspend an interrupted application.
        if guarded { beginAssertion(.mediaQuiesce) }
        cancelTimer(.grace)
        cancelTimer(.outputRecheck)
        removeMeasures()
        emitAudio(.paused)
        let pending = suspend(reason: reason, resuming: outstanding, pause: pause)
        run = .backgroundPaused(space: .none, resuming: outstanding, owedQuiesce: pending)
        if guarded, pending == nil { endAssertion(.mediaQuiesce) }
        endAssertion(.mediaGrace)
    }

    private mutating func quiesceFromWaking(reason: String, pause: OwedPause? = nil, guarded: Bool = false) {
        guard case .backgroundWaking(let stage, _, _, let resuming) = run else { return }
        if guarded { beginAssertion(.mediaQuiesce) }
        cancelTimer(.remoteStartWait)
        emitAudio(.paused)
        var outstanding = resuming
        var owed = pause
        if case .resuming(_, let queue, _, let cancelled) = stage {
            outstanding += 1
            // What the person or the route ended while the guest woke is
            // still owed to the media.
            owed = Self.either(Self.either(cancelled?.pause, queuedEnd(queue)), pause)
        }
        let pending = suspend(reason: reason, resuming: outstanding, pause: owed)
        run = .backgroundPaused(space: .none, resuming: outstanding, owedQuiesce: pending)
        if guarded, pending == nil { endAssertion(.mediaQuiesce) }
        endAssertion(.mediaRemote)
    }

    /// Looks at the rule again and starts or ends the grace period. Only a
    /// guest kept running has one: a verdict that fails starts it, and a
    /// verdict that holds again ends it. A period that is running changes
    /// length when the session's state does (25 s while it waits for
    /// something), and the new length counts from when the media was lost.
    private mutating func syncBackgroundMedia() {
        guard case .backgroundMedia(let grace, let resuming) = run else { return }
        if MediaRule.verdict(run: effectiveRun, state: media, now: now).keeps {
            if case .inGrace = grace {
                cancelTimer(.grace)
                endAssertion(.mediaGrace)
                run = .backgroundMedia(grace: .keeping, resuming: resuming)
            }
            syncRecheckTimer()
            return
        }
        cancelTimer(.outputRecheck)
        let duration = MediaRule.grace(for: media.session)
        switch grace {
        case .keeping:
            beginAssertion(.mediaGrace)
            run = .backgroundMedia(grace: .inGrace(lossAt: now, duration: duration), resuming: resuming)
            armTimer(.grace, after: duration)
        case .inGrace(let lossAt, let current):
            guard current != duration else { return }
            run = .backgroundMedia(grace: .inGrace(lossAt: lossAt, duration: duration), resuming: resuming)
            armTimer(.grace, after: lossAt + duration - now)
        }
    }

    /// Looks again when the output's verdict next changes by itself: the sound
    /// window of a stopped stream ends.
    private mutating func syncRecheckTimer() {
        guard case .backgroundMedia(.keeping, _) = run, let next = media.output.soundWindowExpiresAt(at: now) else {
            cancelTimer(.outputRecheck)
            return
        }
        armTimer(.outputRecheck, after: max(next - now, 0) + Self.recheckSlack)
    }
}
