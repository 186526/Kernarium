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
///   session again; a Pause or Stop by the person, a route loss, a new
///   interruption, another session or the next background edge ends that.
/// - A route loss must end playback whatever the session offers: Pause when
///   it offers it, else Stop, else the guest behind the edge is quiesced.
///   In front, with neither offered, nothing more is done: the person sees
///   the screen.
/// - A guest paused behind the edge with a card that is kept wakes for a
///   remote command and waits `remoteStartWait` for its output.
/// - A quiesce asked while a resume is outstanding is owed until that resume
///   completes, and a return that finds a quiesce owed asks for no new resume,
///   so repeated edges cannot grow the runtime's queue: at most
///   `resumeBound` resumes are ever outstanding, and a space pause that would
///   ask for one more does not begin.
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

    // MARK: Types

    enum TimerKind: Hashable, CaseIterable, Sendable {
        case outputRecheck, grace, interruptionSettle, remoteStartWait
    }

    /// What keeps the process scheduled while the policy waits on iOS.
    enum AssertionKind: Equatable, Sendable {
        case mediaGrace, mediaRemote, mediaInterruption
    }

    enum SpaceState: Equatable, Sendable { case none, paused }

    /// A session of one guest run that something is about.
    struct Target: Equatable, Sendable {
        var package: String
        var run: Int
    }

    /// A Pause the guest owes the media but cannot be asked for yet.
    struct OwedPause: Equatable, Sendable {
        enum Origin: Equatable, Sendable {
            /// An interruption began while the guest resumed: if it ends
            /// before the Pause was sent, it never paused anything.
            case interruption
            case routeLoss
        }
        var target: Target
        var origin: Origin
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

    enum WakeStage: Equatable, Sendable {
        /// The guest is coming back. `queue` is what the person asked and
        /// `autoPlay` the interruption's Play; both go out when it is back.
        case resuming(startedEarly: Bool, queue: [PendingCommand], autoPlay: Target?, cancelled: Bool)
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
        case settlingBackground(Target)
        /// The end came while the foreground resume was under way: the Play
        /// goes out when that resume (`generation`) completes, and no other.
        case awaitingForegroundResume(Target, generation: Int)
    }

    enum RunState: Equatable, Sendable {
        /// No guest runs. A guest that starts while the application is out of
        /// the foreground is paused at once.
        case noGuest(inForeground: Bool, gpuHeld: Bool)
        case foreground(resume: Resume, space: SpaceState)
        /// Out of the foreground with the guest paused. `resuming` counts the
        /// resumes still outstanding, and `owedQuiesce` the quiesce that waits
        /// for the last of them.
        case backgroundPaused(space: SpaceState, resuming: Int, owedQuiesce: String?)
        /// Out of the foreground with the guest running behind its screen.
        case backgroundMedia(grace: Grace, resuming: Int)
        /// Out of the foreground with the guest woken by a command.
        case backgroundWaking(stage: WakeStage, origin: WakeOrigin, generation: Int, resuming: Int)
        case terminated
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
        case mediaSession(MediaSession?, uptimeMs: Int64?, guestRun: Int?)
        case audio(AudioEvent)
        case remote(RemoteCommand)
        case timer(TimerKind, token: Int)
        case beginSpacePause, spacePauseRunning, resumeFromSpacePause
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
    /// The session the person paused or stopped while it played: what an
    /// interruption does next does not make it theirs to resume.
    private(set) var personPaused: String?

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
        default: false
        }
    }

    var gpuHeld: Bool {
        switch run {
        case .noGuest(_, let held): held
        case .backgroundPaused, .backgroundMedia, .backgroundWaking: true
        case .foreground, .terminated: false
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

    /// The guest can be asked something over the adb connection: it is awake
    /// in front, or it runs behind its screen for media and no resume is
    /// under way.
    var guestCanBeAsked: Bool {
        switch run {
        case .foreground(.awake, .none): true
        case .backgroundMedia(_, let resuming): resuming == 0
        default: false
        }
    }

    /// Whether a command can be sent to Android now: as `guestCanBeAsked`, and
    /// a guest woken for a command, once it is back, takes the commands that
    /// follow.
    private var canDispatch: Bool {
        if case .backgroundWaking(.waitingForOutput, _, _, let resuming) = run { return resuming == 0 }
        return guestCanBeAsked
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

    var canResumeFromSpacePause: Bool {
        if case .foreground(_, .paused) = run { return true }
        return false
    }

    // MARK: Inputs

    mutating func handle(_ input: Input, env: Environment, at now: Double) -> [Effect] {
        self.env = env
        self.now = now
        out = []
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
        case .look: syncBackgroundMedia()
        }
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
        guard canDispatch, env.mode.passesMediaThrough, effectiveRun.allowsMedia,
              let session = media.session, session.package == package,
              let op = NowPlayingPlan.op(for: command, state: media, now: now)
        else { return false }
        out.append(.dispatch(op, package: package))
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

    /// Pauses the guest, or owes the pause while a resume is outstanding:
    /// nothing can be asked of a guest that is coming back. Returns what is
    /// owed, to record in the state that follows.
    private mutating func suspend(reason: String, resuming: Int, wait: Bool = true) -> String? {
        media.quiesced(at: now)
        setClockPaused(true)
        guard resuming == 0 else { return reason }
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
        case .noGuest(let front, let gpu): (inFront, held) = (front, gpu)
        case .terminated: (inFront, held) = (true, false)
        default: return
        }
        runGeneration += 1
        resumeFloor = resumeGeneration
        media.reset()
        personPaused = nil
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
        if hadMeasures { removeMeasures() }
        openMicrophone()
        screenTurnedOff = false
        emitAudio(.front)
        media.reset()
        personPaused = nil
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
    /// edge's budget.
    private mutating func leaveForeground(resume: Resume, space: SpaceState, gpuAlreadyHeld: Bool) {
        var resuming = 0
        var owed: OwedPause?
        if case .resuming(let inFlight, _, let pending) = resume { (resuming, owed) = (inFlight, pending) }
        if space == .none, env.mode == .media, owed == nil {
            let verdict = MediaRule.verdict(run: effectiveRun, state: media, now: now)
            switch verdict {
            case .keep:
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
            case .refuse(.notPlaying), .refuse(.noSound), .refuse(.silent):
                if media.cardIsKept(at: now) {
                    out.append(.armGPUHold(after: Self.gpuHoldBound))
                    turnScreenOff()
                    out.append(.holdGPU)
                    emitAudio(.paused)
                    let pending = suspend(reason: "background", resuming: resuming)
                    run = .backgroundPaused(space: .none, resuming: resuming, owedQuiesce: pending)
                    setMarker(true)
                    return
                }
            default:
                break
            }
        }
        if !gpuAlreadyHeld { out.append(.holdGPU) }
        emitAudio(.paused)
        var pending: String?
        if space == .none {
            // A Pause the guest owed is done by the quiesce, and the end of an
            // interruption that owed it may still wake the guest.
            if let owed, owed.origin == .interruption { interruption = .interrupted(owed.target) }
            pending = suspend(reason: "background", resuming: resuming)
        }
        run = .backgroundPaused(space: space, resuming: resuming, owedQuiesce: pending)
        setMarker(true)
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
            returnToForeground(resuming: resuming)
        case .backgroundWaking(let stage, _, _, let resuming):
            cancelTimer(.remoteStartWait)
            endAssertion(.mediaRemote)
            emitAudio(.front)
            out.append(.releaseGPU)
            var outstanding = resuming
            if case .resuming = stage { outstanding += 1 }
            returnToForeground(resuming: outstanding)
        case .backgroundPaused(let space, let resuming, let owedQuiesce):
            var settling: Target?
            if case .settlingBackground(let target) = interruption {
                cancelTimer(.interruptionSettle)
                interruption = .none
                if space == .none, target.run == runGeneration { settling = target }
            }
            emitAudio(.front)
            out.append(.releaseGPU)
            if space == .none {
                var generation = resumeGeneration
                var outstanding = resuming
                if owedQuiesce == nil {
                    // The guest was suspended: it resumes. One whose
                    // quiesce was still owed never was, and the resume it
                    // waits for is the only one needed.
                    resumeGeneration += 1
                    generation = resumeGeneration
                    outstanding += 1
                    out.append(.resumeGuest(generation: generation))
                }
                run = .foreground(resume: .resuming(inFlight: outstanding, generation: generation, owed: nil), space: .none)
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

    /// The guest ran behind the edge: it is back in front as soon as the
    /// resumes still outstanding return.
    private mutating func returnToForeground(resuming: Int) {
        if resuming > 0 {
            run = .foreground(resume: .resuming(inFlight: resuming, generation: resumeGeneration, owed: nil), space: .none)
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
        case .noGuest, .foreground(_, .paused), .backgroundPaused, .terminated:
            break
        }
        endAssertion(.mediaGrace)
        endAssertion(.mediaRemote)
        run = .terminated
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
            if cancelled {
                if let session = media.session, startedEarly || media.isActive(at: now) { endPlayback(of: session) }
                quiesceFromWaking(reason: "media did not start")
                return
            }
            if let autoPlay, autoPlay.run == runGeneration { send(.play, to: autoPlay.package) }
            for queued in queue { send(queued.command, to: queued.package) }
            if startedEarly { promoteWakingToMedia() } else { armTimer(.remoteStartWait, after: Self.remoteStartWait) }
        case .backgroundPaused(let space, let resuming, let owedQuiesce):
            let remaining = max(resuming - 1, 0)
            var pending = owedQuiesce
            if remaining == 0, let reason = owedQuiesce {
                emitOwedQuiesce(reason: reason)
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

    private mutating func emitOwedQuiesce(reason: String) {
        if reason == "interruption" {
            beginAssertion(.mediaInterruption)
            emitQuiesce(reason: reason, wait: true)
            endAssertion(.mediaInterruption)
        } else {
            emitQuiesce(reason: reason, wait: true)
        }
    }

    /// The last foreground resume returned: what the guest owed goes out, and
    /// the Play that an interruption's end waited for if this is the resume it
    /// waited for.
    private mutating func settleAfterForegroundResume(latest: Int, owed: OwedPause?) {
        var paused = false
        if let owed, owed.target.run == runGeneration, let session = media.session,
           session.package == owed.target.package, session.isPlaying {
            paused = endPlayback(of: session)
        }
        switch interruption {
        case .awaitingForegroundResume(let target, let expected):
            interruption = .none
            if target.run == runGeneration, expected == latest { send(.play, to: target.package) }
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

    private mutating func mediaSessionDidChange(_ session: MediaSession?, _ uptimeMs: Int64?, _ guestRun: Int?) {
        guard guestRunning else { return }
        // A frame read of an earlier guest run says nothing of this one.
        if let guestRun, guestRun != runGeneration { return }
        let oldPlaying = media.session?.isPlaying ?? false
        media.update(session: session, uptimeMs: uptimeMs, guestLive: guestLiveForAudio, at: now)
        let package = session?.package
        let playsAfresh = !oldPlaying && (session?.isPlaying ?? false)
        if let paused = personPaused, package != paused || playsAfresh { personPaused = nil }
        switch interruption {
        case .interrupted(let target):
            if package != target.package || playsAfresh { interruption = .none }
        case .settlingBackground(let target), .awaitingForegroundResume(let target, _):
            if package != target.package || playsAfresh { cancelInterruption() }
        case .none:
            break
        }
        if case .foreground(.resuming(let inFlight, let generation, let owed?), let space) = run,
           package != owed.target.package || playsAfresh {
            run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
        }
        syncBackgroundMedia()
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
    /// first; a pause or a stop to one that is paused is already done.
    private mutating func remoteCommand(_ command: RemoteCommand) {
        guard guestRunning else { return }
        let pauses = command == .pause || command == .stop
            || (command == .togglePlayPause && NowPlayingPlan.op(for: .togglePlayPause, state: media, now: now) == .pause)
        if pauses {
            // Whoever pauses or stops the media has said it stays so: no Play
            // that an interruption's end has waiting is sent after it, in any
            // state, and an interruption that begins next does not make the
            // pause its own.
            if let session = media.session { personPaused = session.package }
            cancelInterruption()
            switch run {
            case .backgroundWaking(.resuming(let startedEarly, let queue, _, _), let origin, let wake, let resuming):
                var remaining = queue.filter { $0.command != .play && $0.command != .togglePlayPause }
                var cancelled = remaining.isEmpty
                // What was asked before it still goes out, and the Pause or
                // Stop goes out behind it.
                if !remaining.isEmpty, let session = media.session, remaining.count < Self.queuedCommandLimit {
                    remaining.append(PendingCommand(command: command, package: session.package))
                    cancelled = false
                }
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: startedEarly, queue: remaining, autoPlay: nil, cancelled: cancelled),
                    origin: origin, generation: wake, resuming: resuming)
                return
            case .backgroundWaking(.waitingForOutput, _, _, _):
                if let session = media.session { send(command, to: session.package) }
                quiesceFromWaking(reason: "media did not start")
                return
            default:
                break
            }
        } else if command == .play || command == .togglePlayPause {
            cancelInterruption()
            if personPaused != nil { personPaused = nil }
            if case .foreground(.resuming(let inFlight, let generation, _?), let space) = run {
                run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: space)
            }
        }
        guard env.mode.passesMediaThrough, let session = media.session else { return }
        switch run {
        case .foreground(.awake, .none), .backgroundMedia:
            send(command, to: session.package)
        case .backgroundWaking(.resuming(let startedEarly, var queue, let autoPlay, _), let origin, let wake, let resuming):
            if queue.count + (autoPlay == nil ? 0 : 1) < Self.queuedCommandLimit {
                queue.append(PendingCommand(command: command, package: session.package))
            }
            run = .backgroundWaking(
                stage: .resuming(startedEarly: startedEarly, queue: queue, autoPlay: autoPlay, cancelled: false),
                origin: origin, generation: wake, resuming: resuming)
        case .backgroundWaking(.waitingForOutput, _, _, _):
            send(command, to: session.package)
        case .backgroundPaused(.none, let resuming, nil) where resuming == 0:
            startBackgroundWake(
                origin: .user, queue: [PendingCommand(command: command, package: session.package)], autoPlay: nil)
        default:
            break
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
            guard case .settlingBackground(let target) = interruption else { return }
            interruption = .none
            guard target.run == runGeneration else { return }
            startBackgroundWake(origin: .interruption(package: target.package), queue: [], autoPlay: target)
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
        guard case .foreground(let resume, .paused) = run else { return }
        var existing = 0
        if case .resuming(let inFlight, _, _) = resume { existing = inFlight }
        resumeGeneration += 1
        out.append(.resumeSpacePauser(generation: resumeGeneration))
        run = .foreground(
            resume: .resuming(inFlight: existing + 1, generation: resumeGeneration, owed: nil), space: .none)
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
        case .settlingBackground(let target):
            cancelTimer(.interruptionSettle)
            overtaken = target
        case .awaitingForegroundResume(let target, _):
            overtaken = target
        case .none, .interrupted:
            break
        }
        interruption = .none
        let session = media.session
        let authorised = wasActive && session != nil && session!.package != personPaused
        switch run {
        case .foreground(.awake, .none):
            if wasActive, let session, send(.pause, to: session.package), authorised {
                interruption = .interrupted(Target(package: session.package, run: runGeneration))
            } else if let overtaken {
                interruption = .interrupted(overtaken)
            }
        case .foreground(.resuming(let inFlight, let generation, let previous), .none):
            var owed = previous
            if wasActive, let session, env.mode.passesMediaThrough, effectiveRun.allowsMedia, previous?.origin != .routeLoss {
                let target = Target(package: session.package, run: runGeneration)
                if authorised {
                    owed = OwedPause(target: target, origin: .interruption)
                    interruption = .interrupted(target)
                }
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
            beginAssertion(.mediaInterruption)
            quiesceFromMedia(reason: "interruption")
            endAssertion(.mediaInterruption)
            interruption = armed.map(Interruption.interrupted) ?? overtaken.map(Interruption.interrupted) ?? .none
        case .backgroundWaking(let stage, let origin, _, _):
            var armed: Target?
            switch stage {
            case .resuming(_, let queue, let autoPlay, let cancelled):
                if !cancelled {
                    if let autoPlay {
                        armed = autoPlay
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
            beginAssertion(.mediaInterruption)
            quiesceFromWaking(reason: "interruption")
            endAssertion(.mediaInterruption)
            interruption = armed.map(Interruption.interrupted) ?? overtaken.map(Interruption.interrupted) ?? .none
        case .backgroundPaused, .foreground, .noGuest, .terminated:
            if let overtaken { interruption = .interrupted(overtaken) }
        }
    }

    /// The interruption ended. Media that it paused plays again when iOS says
    /// it should: at once in front, and behind the edge by waking the guest
    /// first, as a remote Play does, after a short wait for another
    /// interruption that may follow at once.
    private mutating func interruptionEnded(shouldResume: Bool) {
        guard case .interrupted(let target) = interruption else {
            if case .settlingBackground = interruption, !shouldResume { cancelInterruption() }
            return
        }
        guard shouldResume, target.run == runGeneration else {
            interruption = .none
            return
        }
        switch run {
        case .foreground(.awake, .none), .backgroundMedia:
            interruption = .none
            send(.play, to: target.package)
        case .foreground(.resuming(let inFlight, let generation, let owed), .none):
            if let owed, owed.origin == .interruption {
                // It began and ended inside the resume, and never paused the
                // player: there is nothing to play again, and nothing to pause.
                interruption = .none
                run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: nil), space: .none)
            } else {
                interruption = .awaitingForegroundResume(target, generation: generation)
            }
        case .backgroundPaused(.none, _, _):
            guard env.mode == .media else {
                interruption = .none
                return
            }
            interruption = .settlingBackground(target)
            armTimer(.interruptionSettle, after: Self.interruptionSettle)
        default:
            interruption = .none
        }
    }

    /// Headphones gone: the iOS convention is to pause, and nothing plays by
    /// itself afterwards. The playback ends whatever the session offers: Pause,
    /// else Stop, else the guest behind the edge is quiesced.
    private mutating func routeLost(wasActive: Bool) {
        cancelInterruption()
        switch run {
        case .foreground(.awake, .none):
            if wasActive, let session = media.session { endPlayback(of: session) }
        case .backgroundMedia:
            if wasActive, let session = media.session, !endPlayback(of: session) {
                quiesceFromMedia(reason: "route lost")
            }
        case .foreground(.resuming(let inFlight, let generation, _), .none):
            if wasActive, let session = media.session, env.mode.passesMediaThrough {
                let owed = OwedPause(target: Target(package: session.package, run: runGeneration), origin: .routeLoss)
                run = .foreground(resume: .resuming(inFlight: inFlight, generation: generation, owed: owed), space: .none)
            }
        case .backgroundWaking(.resuming(let startedEarly, let queue, _, _), let origin, let wake, let resuming):
            if startedEarly || wasActive {
                // Audio already started or buffers: the completion pauses it
                // and quiesces the guest.
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: startedEarly, queue: [], autoPlay: nil, cancelled: true),
                    origin: origin, generation: wake, resuming: resuming)
            } else {
                let remaining = queue.filter { $0.command != .play && $0.command != .togglePlayPause }
                run = .backgroundWaking(
                    stage: .resuming(startedEarly: false, queue: remaining, autoPlay: nil, cancelled: remaining.isEmpty),
                    origin: origin, generation: wake, resuming: resuming)
            }
        case .backgroundWaking(.waitingForOutput, _, _, _):
            if wasActive, let session = media.session { endPlayback(of: session) }
            quiesceFromWaking(reason: "media did not start")
        default:
            break
        }
    }

    /// Ends the playback of `session` as far as the session lets the host:
    /// Pause if it offers it, else Stop. Returns whether a command went out.
    @discardableResult
    private mutating func endPlayback(of session: MediaSession) -> Bool {
        send(.pause, to: session.package) || send(.stop, to: session.package)
    }

    // MARK: Behind the edge

    /// A command or an interruption's end wakes the guest paused behind the
    /// edge: the sink claims the audio session first, the guest resumes under
    /// an assertion, what waits goes out, and the output has `remoteStartWait`
    /// to start.
    private mutating func startBackgroundWake(origin: WakeOrigin, queue: [PendingCommand], autoPlay: Target?) {
        guard case .backgroundPaused(.none, 0, nil) = run,
              env.mode == .media, effectiveRun.allowsMedia, media.cardIsKept(at: now),
              let session = media.session
        else { return }
        let trigger: RemoteCommand
        if let autoPlay {
            guard autoPlay.run == runGeneration, autoPlay.package == session.package else { return }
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
            stage: .resuming(startedEarly: false, queue: queue, autoPlay: autoPlay, cancelled: false),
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
    private mutating func quiesceFromMedia(reason: String) {
        guard case .backgroundMedia(_, let outstanding) = run else { return }
        cancelTimer(.grace)
        cancelTimer(.outputRecheck)
        removeMeasures()
        emitAudio(.paused)
        let pending = suspend(reason: reason, resuming: outstanding)
        run = .backgroundPaused(space: .none, resuming: outstanding, owedQuiesce: pending)
        endAssertion(.mediaGrace)
    }

    private mutating func quiesceFromWaking(reason: String) {
        guard case .backgroundWaking(let stage, _, _, let resuming) = run else { return }
        cancelTimer(.remoteStartWait)
        emitAudio(.paused)
        var outstanding = resuming
        if case .resuming = stage { outstanding += 1 }
        let pending = suspend(reason: reason, resuming: outstanding)
        run = .backgroundPaused(space: .none, resuming: outstanding, owedQuiesce: pending)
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
