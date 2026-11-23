// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The bounded model check of `BackgroundMediaMachine`.
//
// It runs the production value type, with no mock and no sleep, over every
// sequence of at most `ModelLimits.depth` events from a started guest in
// front, drawn from an alphabet of inputs (frames of Android's session,
// output and system audio events, lock screen commands, lifecycle edges,
// resumes that return and ones from an earlier run, a space pause, the
// passing of time that fires the timers that are due, a change of the mode).
// States are deduplicated on a projection of the machine and of the world
// the effects build (ages in buckets that cross every bound the rules have).
// After every transition it asserts the invariants of the design and a set of
// oracles that are computed from the history of inputs, not from the machine:
// the position (`Ghost`), whether the evidence that media plays is current,
// and what a person's Pause, a route loss and an interruption owe.
//
// A violation prints the shortest sequence that reaches it. A sequence that
// has once been found is kept as a named test (`MediaModelFoundTests`).

// MARK: Limits

enum ModelLimits {
    /// The longest sequence of events explored.
    static var depth: Int { Int(ProcessInfo.processInfo.environment["MEDIA_MODEL_DEPTH"] ?? "") ?? 6 }
    /// A guard: the number of distinct states at which the exploration stops.
    static let stateCap = 3_000_000
}

// MARK: Events

enum Ev: Int, CaseIterable {
    // Android's session, as the bridge reports it.
    case aPlay, aBuffer, aPause, aSeek, aStopOnly, aNoActions, aTitle, aStamped, bPause, bPlay, noSession, staleFrame
    // The host's audio output and the system's.
    case started, stopped, released, silence, sound, intBegan, intEndedYes, intEndedNo, routeLost
    // The lock screen.
    case cmdPlay, cmdPause, cmdStop, cmdToggle, cmdNext, cmdSkip
    // The application and the guest.
    case resign, enterBackground, enterForeground, resumeReturns, oldResumeReturns, restart, end, start
    case beginSpace, spaceRunning, resumeSpace, terminate
    // Time, and what is not an event of the world.
    case wait06, wait4, wait15, wait700, staleTimer, modePause, modeMedia
}

// MARK: The world the effects build and the history the oracles read

struct World {
    var gpuHeld = false
    var trim = false
    var throttle = false
    var micClosed = false
    var audio = AudioBackground.front
    var display = true
    var assertions: Set<BackgroundMediaMachine.AssertionKind> = []
    var timers: [BackgroundMediaMachine.TimerKind: (token: Int, due: Double)] = [:]
    var marker = false
    var clockPaused = false
    var spacePauser = false
}

struct GhostFrame: Equatable {
    var package: String
    var state: Int
    var positionMs: Int64
    var updatedMs: Int64
    var offersPause: Bool
    var offersStop: Bool

    var playing: Bool { AndroidPlayback.isPlaying(state) }
    var waiting: Bool { AndroidPlayback.isWaiting(state) }
    var rate: Double { playing && !waiting ? 1 : 0 }
}

/// What the history of inputs says, kept by different rules from the
/// machine's own.
struct Ghost {
    var live = false
    var frame: GhostFrame?
    var renewedAt = -1e9
    var outputRunning = false
    var stoppedAt = -1e9
    var silent = false
    var clock: (ms: Int64, at: Double)?
    // The position.
    var anchorMs: Double?
    var since = 0.0
    var advancing = false
    // What a person and an interruption owe.
    var personPaused = false
    var beganSinceStart = false
    var cancelSinceBegan = false
    var endedYes = false
    var pausedSinceBegan = false
    var beganPackage: String?
    var userPlay = false

    static let duration = 3_600_000.0

    func positionMs(at now: Double) -> Double? {
        guard let anchorMs else { return nil }
        guard advancing else { return anchorMs }
        return min(max(anchorMs + max(now - since, 0) * 1000, 0), Self.duration)
    }

    /// Whether the history says the media plays on current evidence.
    func evidence(at now: Double) -> Bool {
        guard live, let frame, frame.playing else { return false }
        // A silent output masks the evidence; a session that waits with no
        // stream running is silent as a matter of course and keeps its wait.
        if silent && (!frame.waiting || outputRunning) { return false }
        if outputRunning { return true }
        let bound = frame.waiting ? 25.0 : 10.0
        return now - renewedAt <= bound || now - stoppedAt <= bound
    }
}

// MARK: The frames

enum Frames {
    static let a = "com.example.a"
    static let b = "com.example.b"
    static let full: MediaActions = [.play, .pause, .stop, .skipToNext]
    static let seeking: MediaActions = [.play, .pause, .stop, .seekTo]

    static func session(
        _ package: String, _ state: Int, actions: MediaActions = full, positionMs: Int64 = 30_000,
        updatedMs: Int64 = 0, title: String = "t"
    ) -> MediaSession {
        MediaSession(
            package: package, state: state, positionMs: positionMs, speed: 1, updatedMs: updatedMs,
            actions: actions, usage: 1, playbackType: MediaSession.localPlayback, title: title,
            durationMs: 3_600_000, source: .bridge)
    }

    static func of(_ ev: Ev) -> (session: MediaSession?, uptimeMs: Int64?)? {
        switch ev {
        case .aPlay: return (session(a, AndroidPlayback.playing), nil)
        case .aBuffer: return (session(a, AndroidPlayback.buffering), nil)
        case .aPause: return (session(a, AndroidPlayback.paused), nil)
        case .aSeek: return (session(a, AndroidPlayback.playing, actions: seeking, positionMs: 60_000), nil)
        case .aStopOnly: return (session(a, AndroidPlayback.playing, actions: [.stop]), nil)
        case .aNoActions: return (session(a, AndroidPlayback.playing, actions: []), nil)
        case .aTitle: return (session(a, AndroidPlayback.playing, positionMs: 10_000, updatedMs: 500, title: "t2"), nil)
        case .aStamped: return (session(a, AndroidPlayback.playing, positionMs: 10_000, updatedMs: 500), 5_500)
        case .bPause: return (session(b, AndroidPlayback.paused), nil)
        case .bPlay: return (session(b, AndroidPlayback.playing), nil)
        case .noSession: return (nil, nil)
        case .staleFrame: return (session(a, AndroidPlayback.playing), nil)
        default: return nil
        }
    }
}

// MARK: The simulation

struct Sim {
    typealias M = BackgroundMediaMachine

    var machine = M()
    var env = M.Environment(mode: .media, run: MediaRunConditions(), displayActive: true)
    var now = 1_000.0
    var world = World()
    var ghost = Ghost()
    var outstanding: [Int] = []
    var orphans: [Int] = []
    var staleRun = -1
    var previous: Ev?
    var violations: [String] = []
    var trace: [Ev] = []
    var dispatched: [(AndroidMediaOp, String)] = []

    /// A guest started and in front: the root of the exploration.
    static func started() -> Sim {
        var sim = Sim()
        _ = sim.feed(.guestDidStart)
        sim.ghost.live = sim.machine.guestRunning
        return sim
    }

    mutating func fail(_ message: String) { violations.append(message) }

    // MARK: Feeding the machine

    mutating func feed(_ input: M.Input) -> [M.Effect] {
        env.displayActive = world.display
        let before = machine
        let effects = machine.handle(input, env: env, at: now)
        absorb(effects, before: before, input: input)
        return effects
    }

    private mutating func absorb(_ effects: [M.Effect], before: M, input: M.Input) {
        var quiesced = false
        for (index, effect) in effects.enumerated() {
            switch effect {
            case .holdGPU:
                if world.gpuHeld { fail("I1: holdGPU while held") }
                world.gpuHeld = true
            case .releaseGPU:
                if !world.gpuHeld { fail("I1: releaseGPU while not held") }
                world.gpuHeld = false
            case .quiesce, .beginSpacePauser:
                if world.trim || world.throttle { fail("I2: \(effect) while the guest is throttled or trimmed") }
                quiesced = true
                if case .beginSpacePauser = effect { world.spacePauser = true }
                for kind in [M.AssertionKind.mediaGrace, .mediaRemote] where world.assertions.contains(kind) {
                    // The assertion must end after the quiesce, in this list.
                    let ends = effects[(index + 1)...].contains { $0 == .endAssertion(kind) }
                    if !ends, !effects.contains(.endAssertion(kind)) {
                        // A grace or remote assertion may outlive a quiesce only
                        // in a state that holds none (checked with the state).
                    }
                }
            case .setTrim(let value): world.trim = value
            case .setThrottle(let value): world.throttle = value
            case .setMicClosed(let value):
                if world.micClosed == value, !isRestartReapply(input) { fail("redundant setMicClosed(\(value))") }
                world.micClosed = value
            case .setAudio(let mode):
                if world.audio == mode { fail("redundant setAudio(\(mode))") }
                world.audio = mode
            case .pressPowerKey: world.display.toggle()
            case .waitDisplayOff: break
            case .flush: break
            case .armGPUHold: break
            case .resumeGuest(let generation): outstanding.append(generation)
            case .resumeSpacePauser(let generation):
                outstanding.append(generation)
                world.spacePauser = false
            case .endSpacePauser: world.spacePauser = false
            case .armMarker: world.marker = true
            case .disarmMarker:
                if !world.marker { fail("disarm of a marker not armed") }
                world.marker = false
            case .pauseRunClock:
                if world.clockPaused { fail("pause of a clock paused") }
                world.clockPaused = true
            case .resumeRunClock:
                if !world.clockPaused { fail("resume of a clock running") }
                world.clockPaused = false
            case .beginAssertion(let kind):
                if world.assertions.contains(kind) { fail("assertion \(kind) begun twice") }
                world.assertions.insert(kind)
            case .endAssertion(let kind):
                if !world.assertions.contains(kind) { fail("assertion \(kind) ended but not held") }
                world.assertions.remove(kind)
            case .armTimer(let kind, let after, let token):
                if world.timers[kind] != nil { fail("timer \(kind) armed twice without a cancel") }
                world.timers[kind] = (token, now + after)
            case .cancelTimer(let kind):
                if world.timers[kind] == nil { fail("cancel of a timer not armed: \(kind)") }
                world.timers.removeValue(forKey: kind)
            case .dispatch(let op, let package):
                dispatched.append((op, package))
                if !env.mode.passesMediaThrough { fail("I4: dispatch in a mode that passes nothing") }
                if !env.run.allowsMedia { fail("I4: dispatch while the run forbids media") }
                if before.isSpacePaused { fail("I4: dispatch to a guest paused for space") }
                if !before.guestRunning { fail("I4: dispatch with no guest") }
                if machine.media.session?.package != package { fail("I4: dispatch to a package that is not the session's") }
            }
        }
        _ = quiesced
    }

    private func isRestartReapply(_ input: M.Input) -> Bool {
        if case .guestDidRestart = input { return true }
        return false
    }

    // MARK: Time

    mutating func advance(by seconds: Double) {
        let target = now + seconds
        while let (kind, armed) = world.timers.min(by: { $0.value.due < $1.value.due }), armed.due <= target {
            now = max(now, armed.due)
            world.timers.removeValue(forKey: kind)
            let before = self
            let effects = feed(.timer(kind, token: armed.token))
            ghostAfter(.timer(kind, token: armed.token), before: before, effects: effects)
            Oracles.check(.timerFired, before: before, after: &self, effects: effects)
        }
        now = target
    }

    // MARK: Applying one event

    /// Applies `ev`; false when the event is not possible in this state (a
    /// resume that is not outstanding cannot return).
    mutating func apply(_ ev: Ev) -> Bool {
        let before = self
        var effects: [M.Effect] = []
        switch ev {
        case .aPlay, .aBuffer, .aPause, .aSeek, .aStopOnly, .aNoActions, .aTitle, .aStamped, .bPause, .bPlay, .noSession:
            let frame = Frames.of(ev)!
            effects = feed(.mediaSession(frame.session, uptimeMs: frame.uptimeMs, guestRun: machine.runGeneration))
        case .staleFrame:
            guard staleRun >= 0 else { return false }
            let frame = Frames.of(ev)!
            effects = feed(.mediaSession(frame.session, uptimeMs: nil, guestRun: staleRun))
        case .started: effects = feed(.audio(.outputStarted))
        case .stopped: effects = feed(.audio(.outputStopped))
        case .released: effects = feed(.audio(.outputReleased))
        case .silence: effects = feed(.audio(.silence))
        case .sound: effects = feed(.audio(.sound))
        case .intBegan: effects = feed(.audio(.interruptionBegan))
        case .intEndedYes: effects = feed(.audio(.interruptionEnded(shouldResume: true)))
        case .intEndedNo: effects = feed(.audio(.interruptionEnded(shouldResume: false)))
        case .routeLost: effects = feed(.audio(.routeLost))
        case .cmdPlay: effects = feed(.remote(.play))
        case .cmdPause: effects = feed(.remote(.pause))
        case .cmdStop: effects = feed(.remote(.stop))
        case .cmdToggle: effects = feed(.remote(.togglePlayPause))
        case .cmdNext: effects = feed(.remote(.nextTrack))
        case .cmdSkip: effects = feed(.remote(.skipForward(seconds: 15)))
        case .resign: effects = feed(.willResignActive)
        case .enterBackground:
            effects = feed(.didEnterBackground)
            if effects.contains(.waitDisplayOff) { effects += feed(.look) }
        case .enterForeground: effects = feed(.willEnterForeground)
        case .resumeReturns:
            guard !outstanding.isEmpty else { return false }
            effects = feed(.resumeCompleted(generation: outstanding.removeFirst()))
        case .oldResumeReturns:
            guard !orphans.isEmpty else { return false }
            effects = feed(.resumeCompleted(generation: orphans.removeFirst()))
        case .restart:
            guard machine.guestRunning else { return false }
            staleRun = machine.runGeneration
            effects = feed(.guestDidRestart)
        case .end:
            guard machine.guestRunning else { return false }
            staleRun = machine.runGeneration
            effects = feed(.guestDidEnd)
            orphans += outstanding
            outstanding = []
        case .start:
            guard !machine.guestRunning, !machine.run.isTerminated else { return false }
            staleRun = machine.runGeneration
            effects = feed(.guestDidStart)
            orphans += outstanding
            outstanding = []
        case .beginSpace:
            guard machine.canBeginSpacePause else { return false }
            effects = feed(.beginSpacePause)
        case .spaceRunning:
            guard world.spacePauser, machine.isSpacePaused else { return false }
            world.spacePauser = false
            effects = feed(.spacePauseRunning)
        case .resumeSpace:
            guard world.spacePauser, machine.inForeground, machine.canResumeFromSpacePause else { return false }
            effects = feed(.resumeFromSpacePause)
        case .terminate:
            effects = feed(.willTerminate)
            orphans += outstanding
            outstanding = []
        case .wait06: advance(by: 0.6); effects = []
        case .wait4: advance(by: 4); effects = []
        case .wait15: advance(by: 15); effects = []
        case .wait700: advance(by: 700); effects = []
        case .staleTimer: effects = feed(.timer(.grace, token: -1))
        case .modePause: env.mode = .pause
        case .modeMedia: env.mode = .media
        }
        orphans = Array(orphans.suffix(2))
        trace.append(ev)
        ghostAfter(nil, event: ev, before: before, effects: effects)
        Oracles.check(.event(ev), before: before, after: &self, effects: effects)
        Oracles.checkState(&self)
        previous = ev
        return true
    }

    // MARK: The ghost

    /// Updates the history the oracles read, by rules of its own.
    mutating func ghostAfter(_ input: M.Input?, event: Ev? = nil, before: Sim, effects: [M.Effect]) {
        guard before.ghost.live || event == .start || event == .restart || machine.guestRunning else {
            ghost.live = machine.guestRunning
            return
        }
        // Freeze the position at the instant of the event.
        if ghost.advancing, let ms = ghost.positionMs(at: now) { ghost.anchorMs = ms }
        ghost.advancing = false

        let liveBefore = before.machine.guestLiveForAudio
        switch event {
        case .some(.aPlay), .some(.aBuffer), .some(.aPause), .some(.aSeek), .some(.aStopOnly), .some(.aNoActions),
             .some(.aTitle), .some(.aStamped), .some(.bPause), .some(.bPlay), .some(.noSession):
            if before.machine.guestRunning { ghostFrame(event!, live: liveBefore) }
        case .some(.started):
            if liveBefore { ghost.outputRunning = true }
        case .some(.stopped), .some(.released):
            if ghost.outputRunning { ghost.stoppedAt = now }
            ghost.outputRunning = false
        case .some(.silence): ghost.silent = true
        case .some(.sound): ghost.silent = false
        case .some(.intBegan):
            ghost.beganSinceStart = true
            ghost.cancelSinceBegan = ghost.personPaused
            ghost.endedYes = false
            ghost.pausedSinceBegan = false
            ghost.beganPackage = ghost.frame?.package
        case .some(.intEndedYes):
            if ghost.beganSinceStart { ghost.endedYes = true }
        case .some(.routeLost):
            ghost.cancelSinceBegan = true
        case .some(.cmdPause), .some(.cmdStop):
            ghost.personPaused = true
            ghost.cancelSinceBegan = true
            ghost.userPlay = false
        case .some(.cmdToggle):
            // What plays is sound that reaches the output: a silent one does
            // not, and a toggle then asks for the Play.
            if ghost.outputRunning, !ghost.silent, ghost.frame?.playing == true {
                // A toggle of what plays asks for a Pause. Where the session
                // offers none, nothing is sent and nothing is paused: only
                // what waited for the media to play is cancelled.
                ghost.cancelSinceBegan = true
                if ghost.frame?.offersPause == true {
                    ghost.personPaused = true
                    ghost.userPlay = false
                } else {
                    ghost.personPaused = false
                }
            } else {
                ghost.personPaused = false
                ghost.userPlay = true
            }
        case .some(.cmdPlay), .some(.cmdNext):
            if event == .cmdPlay { ghost.personPaused = false }
            ghost.userPlay = true
        case .some(.restart), .some(.end), .some(.start):
            ghostReset()
        case .some(.terminate):
            ghostReset()
        default:
            break
        }
        if effects.contains(where: { if case .dispatch(let op, _) = $0 { return op == .pause || op == .stop }; return false })
            || effects.contains(where: { if case .quiesce = $0 { return true }; return false }) {
            ghost.pausedSinceBegan = true
        }
        // A guest that is not live plays nothing.
        if before.machine.guestLiveForAudio, !machine.guestLiveForAudio {
            ghost.outputRunning = false
            // What a quiesced guest played is gone with it; its frame says
            // nothing new until the session changes.
            ghost.renewedAt = -1e9
            ghost.stoppedAt = -1e9
        }
        ghost.live = machine.guestRunning
        let moves = ghost.live && machine.guestLiveForAudio && ghost.frame.map { $0.rate != 0 } == true
            && ghost.outputRunning && !ghost.silent && ghost.anchorMs != nil
        if moves { ghost.advancing = true; ghost.since = now }
    }

    private mutating func ghostReset() {
        let alive = machine.guestRunning
        ghost = Ghost()
        ghost.live = alive
    }

    private mutating func ghostFrame(_ ev: Ev, live: Bool) {
        let frame = Frames.of(ev)!
        guard let session = frame.session else {
            ghost.frame = nil
            ghost.anchorMs = nil
            ghost.renewedAt = -1e9
            return
        }
        let old = ghost.frame
        let new = GhostFrame(
            package: session.package, state: session.state, positionMs: session.positionMs,
            updatedMs: session.updatedMs, offersPause: session.actions.contains(.pause),
            offersStop: session.actions.contains(.stop))
        if let uptime = frame.uptimeMs { ghost.clock = (uptime, now) }
        // Evidence is renewed by a frame that says something new.
        if old == nil || old!.package != new.package || !old!.playing || new.waiting != old!.waiting && new.waiting {
            // A guest that is not awake to be heard gives no evidence.
            if new.playing, live { ghost.renewedAt = now }
        }
        if let paused = ghost.frame?.package, paused != new.package || (!(old?.playing ?? false) && new.playing) {
            ghost.personPaused = false
        } else if old == nil || (!(old?.playing ?? false) && new.playing) {
            ghost.personPaused = false
        }
        ghost.frame = new
        if session.positionMs < 0 {
            ghost.anchorMs = nil
            return
        }
        if frame.uptimeMs == nil, session.updatedMs > 0, ghost.anchorMs != nil, let old, old.package == new.package,
           old.state == new.state, old.positionMs == new.positionMs, old.updatedMs == new.updatedMs {
            return
        }
        var carry = 0.0
        if session.updatedMs > 0, new.rate != 0 {
            var reference: Int64?
            if let uptime = frame.uptimeMs { reference = uptime } else if let clock = ghost.clock {
                reference = clock.ms + Int64(min(max(now - clock.at, 0), 86_400) * 1000)
            }
            if let reference, reference > session.updatedMs {
                carry = min(Double(reference - session.updatedMs), 86_400_000)
            }
        }
        ghost.anchorMs = min(max(Double(session.positionMs) + carry * new.rate, 0), Ghost.duration)
    }
}

// MARK: Oracles and invariants

enum Oracles {
    enum Cause { case event(Ev), timerFired }

    static func check(_ cause: Cause, before: Sim, after: inout Sim, effects: [Sim.M.Effect]) {
        let machine = after.machine
        let now = after.now
        let dispatches = effects.compactMap { effect -> (AndroidMediaOp, String)? in
            if case .dispatch(let op, let package) = effect { return (op, package) }
            return nil
        }
        let hasPlay = dispatches.contains { $0.0 == .play }
        guard case .event(let ev) = cause else {
            // A timer fired: an automatic Play may come of the settle timer.
            if hasPlay { checkAutomaticPlay(&after, before: before, dispatches: dispatches, cause: "a timer") }
            return
        }

        // The position, from the history of inputs.
        if let expected = after.ghost.positionMs(at: now) {
            guard let actual = machine.media.positionSeconds(at: now) else {
                after.fail("N7/N13: the machine has no position, the history says \(expected / 1000)")
                return
            }
            if abs(actual * 1000 - expected) > 0.5 { after.fail("position \(actual) s, the history says \(expected / 1000) s") }
            let later = machine.media.positionSeconds(at: now + 100)!
            if !after.ghost.advancing, abs(later - actual) > 1e-9 { after.fail("a position that does not advance moved by \(later - actual)") }
            if after.ghost.advancing, after.ghost.anchorMs != nil,
               abs(later * 1000 - (after.ghost.positionMs(at: now + 100) ?? 0)) > 0.5 {
                after.fail("position at +100 s is \(later), the history says \((after.ghost.positionMs(at: now + 100) ?? 0) / 1000)")
            }
        } else if machine.media.positionSeconds(at: now) != nil, after.machine.guestRunning {
            after.fail("the machine has a position the history does not")
        }

        // A relative skip lands where the position stands.
        if ev == .cmdSkip, let seek = dispatches.first, case .seek(let target) = seek.0, let ms = after.ghost.positionMs(at: now) {
            if abs(Double(target) - min(ms + 15_000, Ghost.duration)) > 1 { after.fail("N7: skip to \(target) from \(ms)") }
        }

        // An automatic Play is the end of an interruption that paused the
        // session, and only that.
        if hasPlay, !isUserCommand(ev) { checkAutomaticPlay(&after, before: before, dispatches: dispatches, cause: "\(ev)") }

        // A route loss while the media plays on current evidence ends it.
        if ev == .routeLost {
            let ghost = before.ghost
            let live = before.machine.guestCanBeAsked || before.machine.run.isWaitingForOutput
            if live, env(before).mode == .media, ghost.evidence(at: before.now), let frame = ghost.frame,
               frame.offersPause || frame.offersStop {
                let ended = dispatches.contains { $0.0 == .pause || $0.0 == .stop }
                if !ended { after.fail("I7: route lost while the media plays, and nothing ended it") }
            }
            if !ghost.evidence(at: before.now), dispatches.contains(where: { $0.0 == .pause }) {
                after.fail("I9: a route loss with no current evidence paused the session")
            }
        }
        // A BUFFERING frame that is new, and a route loss at once: a Pause,
        // whatever the machine's evidence says. A frame that repeats a wait
        // already reported renews nothing, and a masked output has none.
        if ev == .routeLost, before.previous == .aBuffer, before.machine.run.isForegroundAwake, env(before).mode == .media,
           before.ghost.live, before.now - before.ghost.renewedAt < 1, !(before.ghost.silent && before.ghost.outputRunning) {
            if !dispatches.contains(where: { $0.0 == .pause && $0.1 == Frames.a }) {
                after.fail("N11: BUFFERING then a route loss sent no Pause")
            }
        }
        if ev == .intBegan, !before.ghost.evidence(at: before.now), dispatches.contains(where: { $0.0 == .pause }) {
            after.fail("I9: an interruption with no current evidence paused the session")
        }

        // I8: an interruption behind the edge always quiesces the guest.
        if ev == .intBegan {
            switch before.machine.run {
            case .backgroundMedia, .backgroundWaking:
                if case .backgroundPaused = machine.run {} else { after.fail("I8: a background interruption did not quiesce") }
            default: break
            }
        }

        // R1: a frame of an earlier run is not current.
        if ev == .staleFrame {
            if !effects.isEmpty || machine.media != before.machine.media { after.fail("R1: a stale frame was taken") }
        }
        // R3: a resume of an earlier run only arrives.
        if ev == .oldResumeReturns {
            if !effects.isEmpty || machine.run != before.machine.run || machine.interruption != before.machine.interruption {
                after.fail("R3: a resume of an earlier run changed the state")
            }
        }
        // N8: a Pause or Stop leaves nothing for an interruption's end to do.
        if ev == .cmdPause || ev == .cmdStop {
            if case .none = machine.interruption {} else { after.fail("N8: a Pause or Stop left a recovery") }
        }
        // D3: a Pause owed after a route loss is not kept running.
        if ev == .enterBackground, case .foreground(.resuming(_, _, let owed?), _) = before.machine.run, owed.origin == .routeLoss {
            if case .backgroundMedia = machine.run { after.fail("D3: media kept running with a Pause owed") }
        }
        // D6: a guest that starts behind the edge is paused at once.
        if ev == .start, !before.machine.inForeground, case .noGuest = before.machine.run {
            if case .backgroundPaused = machine.run {} else { after.fail("D6: a guest started behind the edge is not paused") }
        }
        // D7: a route loss ends the playback whatever the session offers.
        if ev == .routeLost, case .backgroundMedia = before.machine.run, before.ghost.evidence(at: before.now),
           let frame = before.ghost.frame, !frame.offersPause, !frame.offersStop {
            if case .backgroundPaused = machine.run {} else { after.fail("D7: nothing ended the playback of a session that offers neither") }
        }
    }

    private static func env(_ sim: Sim) -> Sim.M.Environment { sim.env }

    private static func isUserCommand(_ ev: Ev) -> Bool {
        switch ev {
        case .cmdPlay, .cmdToggle, .cmdNext, .cmdSkip: true
        default: false
        }
    }

    private static func checkAutomaticPlay(_ sim: inout Sim, before: Sim, dispatches: [(AndroidMediaOp, String)], cause: String) {
        guard let play = dispatches.first(where: { $0.0 == .play }) else { return }
        let ghost = sim.ghost
        if ghost.userPlay { return }
        if !ghost.endedYes { sim.fail("I6: Play (\(cause)) with no interruption end that advised resuming") }
        if ghost.cancelSinceBegan { sim.fail("I5: Play (\(cause)) after a Pause, a Stop or a route loss") }
        if !ghost.pausedSinceBegan { sim.fail("D2: Play (\(cause)) for an interruption that paused nothing") }
        if ghost.frame?.package != play.1 || ghost.beganPackage != play.1 {
            sim.fail("R5: Play (\(cause)) to \(play.1), the session that was interrupted was \(ghost.beganPackage ?? "none")")
        }
    }

    // MARK: State invariants

    static func checkState(_ sim: inout Sim) {
        let m = sim.machine
        let w = sim.world
        func fail(_ text: String) { sim.violations.append(text) }

        if m.run.isTerminated {
            // Nothing is asked of a guest that will exit, and nothing waits.
            if !m.armedTimers.isEmpty { fail("I12: timers after terminate") }
            if !w.assertions.isEmpty { fail("I12: assertions after terminate") }
            return
        }
        // I1, I3.
        if !m.run.isTerminated, w.gpuHeld != m.gpuHeld { fail("I1: the hold is \(w.gpuHeld), the state says \(m.gpuHeld)") }
        if m.audio != w.audio { fail("I3: the machine's audio level is not the one set") }
        if case .terminated = m.run {} else if m.audio != m.desiredAudio { fail("I3: the audio level \(m.audio) is not \(m.desiredAudio)") }
        // The microphone.
        if w.micClosed != m.microphoneClosed { fail("mic: the effects and the state disagree") }
        if m.microphoneClosed {
            switch m.run {
            case .backgroundMedia, .backgroundWaking: break
            case .backgroundPaused: break
            // The microphone opens when the resume that brings the guest back
            // returns; the awake state below is the one that must have it.
            case .foreground(.resuming, .none): break
            // A guest paused for space in front has its screen and microphone
            // given back when the person resumes it.
            case .foreground(_, .paused): break
            default: fail("mic closed in \(m.run)")
            }
        }
        // I12: hygiene.
        let armed = m.armedTimers
        if Set(armed.keys) != Set(w.timers.keys) { fail("timers: the state says \(armed.keys), the effects \(w.timers.keys)") }
        for (kind, token) in armed where w.timers[kind]?.token != token { fail("timer \(kind) has a different token") }
        switch m.run {
        case .noGuest, .foreground, .terminated:
            if !armed.isEmpty { fail("I12: timers \(armed.keys) in \(m.run)") }
            if !w.assertions.isEmpty { fail("I12: assertions \(w.assertions) in \(m.run)") }
        case .backgroundMedia(let grace, _):
            for kind in armed.keys where kind != .grace && kind != .outputRecheck { fail("I12: timer \(kind) in backgroundMedia") }
            if w.assertions.contains(.mediaRemote) || w.assertions.contains(.mediaInterruption) { fail("I12: a remote or interruption assertion in backgroundMedia") }
            switch grace {
            case .keeping:
                if armed[.grace] != nil || w.assertions.contains(.mediaGrace) { fail("I10: a grace while keeping") }
            case .inGrace(let lossAt, let duration):
                if armed[.grace] == nil || !w.assertions.contains(.mediaGrace) { fail("I10: a grace without its timer or assertion") }
                // A grace that a changed session shortens past now ends at once.
                if let due = w.timers[.grace]?.due, abs(due - max(lossAt + duration, sim.now)) > 1e-6 {
                    fail("R11/I10: the grace ends at \(due - lossAt) s after the loss, not \(duration)")
                }
                if duration > 25 { fail("I10: a grace of \(duration) s") }
                if armed[.outputRecheck] != nil { fail("I10: a recheck in a grace") }
            }
        case .backgroundWaking(let stage, _, _, _):
            for kind in armed.keys where kind != .remoteStartWait { fail("I12: timer \(kind) in backgroundWaking") }
            if !w.assertions.contains(.mediaRemote) { fail("I12: no remote assertion while waking") }
            if w.assertions.contains(.mediaGrace) || w.assertions.contains(.mediaInterruption) { fail("I12: a grace or interruption assertion while waking") }
            if case .waitingForOutput = stage {
                if armed[.remoteStartWait] == nil { fail("I12: waiting for output with no wait timer") }
            } else if armed[.remoteStartWait] != nil { fail("I12: a wait timer while resuming") }
        case .backgroundPaused:
            for kind in armed.keys where kind != .interruptionSettle { fail("I12: timer \(kind) in backgroundPaused") }
            if !w.assertions.isEmpty { fail("I12: assertions \(w.assertions) in backgroundPaused") }
        }
        // Settle timer and its state go together.
        if case .settlingBackground = m.interruption {
            if armed[.interruptionSettle] == nil { fail("I12: settling with no timer") }
            if case .backgroundPaused(.none, _, _) = m.run {} else { fail("settling outside backgroundPaused") }
        } else if armed[.interruptionSettle] != nil { fail("I12: a settle timer with nothing settling") }
        if case .awaitingForegroundResume = m.interruption {
            if case .foreground(.resuming, _) = m.run {} else { fail("I6: awaiting a resume outside the foreground resume") }
        }
        // I10: behind the edge the rule decides, and holds a bound.
        if case .backgroundMedia(let grace, _) = m.run {
            let keeps = MediaRule.verdict(run: sim.env.run, state: m.media, now: sim.now).keeps
            switch grace {
            case .keeping:
                if !keeps { fail("I10: keeping on a verdict that refuses") }
                if case .stopped = m.media.output.stream, armed[.outputRecheck] == nil { fail("I10: a stopped stream and no look") }
            case .inGrace:
                if keeps { fail("I10: in a grace on a verdict that holds") }
            }
        }
        // Resumes outstanding are the runtime's, and bounded (D8).
        let outstanding = sim.outstanding.count
        if m.guestRunning, m.resumesInFlight != outstanding { fail("resumes: the state says \(m.resumesInFlight), \(outstanding) are outstanding") }
        if !m.guestRunning, m.resumesInFlight != 0 { fail("resumes counted with no guest") }
        if m.resumesInFlight > 2 { fail("D8: \(m.resumesInFlight) resumes outstanding") }
        if case .backgroundPaused(_, let resuming, let owed?) = m.run, resuming == 0 { fail("a quiesce owed with no resume outstanding: \(owed)") }
        // Space.
        if w.spacePauser != m.isSpacePaused {
            // A pause that the pauser ended itself (settle returned running) is
            // fed back as `.spacePauseRunning`; until then they may differ.
            if !(m.isSpacePaused && !w.spacePauser) { fail("space: the pauser says \(w.spacePauser), the state \(m.isSpacePaused)") }
        }
        // I13 and the marker and the clock.
        switch m.run {
        case .foreground(.awake, .none):
            if w.marker { fail("the marker stays armed with the guest awake in front") }
            if w.clockPaused { fail("the run clock stops with the guest awake in front") }
            if m.screenTurnedOff { fail("I13: the screen is left off in front") }
        case .noGuest(true, _):
            if w.marker { fail("the marker stays armed in front with no guest") }
        case .backgroundPaused(.none, _, _):
            if !w.clockPaused { fail("the run clock runs with the guest paused") }
        case .foreground(.resuming, .none):
            if !w.clockPaused { fail("the run clock runs while the guest resumes") }
        default:
            break
        }
        // The card and the verdict read one state (I14).
        if let session = m.media.session, m.guestRunning {
            let playing = m.media.isPlayingNow(at: sim.now)
            let rate = playing ? session.playbackRate : 0
            if let plan = NowPlayingPlan.make(state: m.media, mode: .media, now: sim.now) {
                if (plan.playback == .playing) != playing { fail("I14: the card and the state disagree on playing") }
                if plan.rate != rate { fail("I14: the card's rate is \(plan.rate), not \(rate)") }
            }
        }
        // I11: a position that does not advance stands still.
        if let position = m.media.position, !position.isAdvancing {
            if let a = m.media.positionSeconds(at: sim.now), let b = m.media.positionSeconds(at: sim.now + 1_000), a != b {
                fail("I11: a position that does not advance moved")
            }
        }
    }
}

extension BackgroundMediaMachine.RunState {
    var isTerminated: Bool {
        if case .terminated = self { return true }
        return false
    }

    var isWaitingForOutput: Bool {
        if case .backgroundWaking(.waitingForOutput, _, _, let resuming) = self { return resuming == 0 }
        return false
    }

    var isForegroundAwake: Bool {
        if case .foreground(.awake, .none) = self { return true }
        return false
    }
}

// MARK: The explorer

struct ModelKey: Hashable {
    var text: String
}

enum Explorer {
    static func bucket(_ age: Double) -> Int {
        switch age {
        case ..<0.001: 0
        case ...3: 1
        case ...10: 2
        case ...25: 3
        case ...600: 4
        default: 5
        }
    }

    static func remaining(_ due: Double, _ now: Double) -> Int {
        switch due - now {
        case ..<0.001: 0
        case ...0.6: 1
        case ...3.1: 2
        case ...10.1: 3
        default: 4
        }
    }

    static func key(_ sim: Sim) -> ModelKey {
        let m = sim.machine
        var parts: [String] = []
        switch m.run {
        case .noGuest(let front, let held): parts.append("N\(front)\(held)")
        case .foreground(let resume, let space):
            switch resume {
            case .awake: parts.append("Fa\(space)")
            case .resuming(let n, _, let owed): parts.append("Fr\(n)\(owed.map { "\($0.origin)" } ?? "-")\(space)")
            }
        case .backgroundPaused(let space, let n, let owed): parts.append("P\(space)\(n)\(owed ?? "-")")
        case .backgroundMedia(let grace, let n):
            switch grace {
            case .keeping: parts.append("Mk\(n)")
            case .inGrace(let lossAt, let duration): parts.append("Mg\(n)d\(Int(duration))a\(bucket(sim.now - lossAt))")
            }
        case .backgroundWaking(let stage, let origin, _, let n):
            switch stage {
            case .resuming(let early, let queue, let auto, let cancelled):
                parts.append("Wr\(n)\(early)\(queue.map { "\($0.command)" })\(auto != nil)\(cancelled)\(origin)")
            case .waitingForOutput: parts.append("Ww\(n)\(origin)")
            }
        case .terminated: parts.append("T")
        }
        switch m.interruption {
        case .none: parts.append("i-")
        case .interrupted(let t): parts.append("ii\(t.package.suffix(1))\(t.run == m.runGeneration)")
        case .settlingBackground(let t): parts.append("is\(t.package.suffix(1))\(t.run == m.runGeneration)")
        case .awaitingForegroundResume(let t, let g): parts.append("ia\(t.package.suffix(1))\(t.run == m.runGeneration)\(g == m.resumeGeneration)")
        }
        let media = m.media
        if let s = media.session { parts.append("s\(s.package.suffix(1))\(s.state)\(s.actions.rawValue)\(s.updatedMs > 0)") } else { parts.append("s-") }
        switch media.output.stream {
        case .idle: parts.append("o0")
        case .running: parts.append("o1")
        case .stopped(let at): parts.append("o2\(bucket(sim.now - at))")
        }
        parts.append("\(media.output.silent)")
        switch media.evidence {
        case .none: parts.append("e-")
        case .sounding: parts.append("e!")
        // Evidence past its bound is as good as none, folded or not yet.
        case .fresh(let at, let bound):
            parts.append(sim.now - at > bound ? "e-" : "ef\(bucket(sim.now - at))\(Int(bound))")
        }
        switch media.card {
        case .none: parts.append("c-")
        case .playing:
            // A card that played, with its stream stopped past the sound
            // window, is kept from the end of the window, folded or not yet.
            if case .stopped(let at) = media.output.stream, sim.now - at > OutputState.stopWindow {
                parts.append("ck\(bucket(sim.now - (at + OutputState.stopWindow)))")
            } else {
                parts.append("cp")
            }
        case .kept(_, let at): parts.append("ck\(bucket(sim.now - at))")
        }
        parts.append("p\(media.position != nil)\(media.position?.isAdvancing ?? false)")
        parts.append("pp\(m.personPaused != nil)")
        for kind in BackgroundMediaMachine.TimerKind.allCases {
            if let armed = sim.world.timers[kind] { parts.append("t\(kind)\(remaining(armed.due, sim.now))") }
        }
        parts.append("w\(sim.world.display)\(sim.world.spacePauser)\(sim.outstanding.count)\(min(sim.orphans.count, 2))\(sim.staleRun >= 0)")
        parts.append("m\(sim.env.mode)")
        let g = sim.ghost
        parts.append("g\(g.live)\(g.outputRunning)\(g.silent)\(g.personPaused)\(g.beganSinceStart)\(g.cancelSinceBegan)\(g.endedYes)\(g.pausedSinceBegan)\(g.userPlay)\(g.beganPackage?.suffix(1) ?? "-")")
        parts.append("ga\(g.anchorMs != nil)\(g.advancing)\(bucket(sim.now - g.renewedAt))\(g.outputRunning ? 0 : bucket(sim.now - g.stoppedAt))\(g.clock != nil)")
        parts.append("pv\(sim.previous == .aBuffer)")
        return ModelKey(text: parts.joined(separator: "|"))
    }

    struct Result {
        var states = 0
        var transitions = 0
        var maxDepth = 0
        var seconds = 0.0
        var violation: (trace: [Ev], messages: [String])?
        /// Every state kept, for tests that start from them.
        var reached: [Sim] = []
    }

    /// What one level of the search gathers from the workers: each takes a
    /// slice of the frontier, expands it against the states already seen
    /// (read only while they work) and hands back what is new in its slice.
    private final class Gather: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var found: [(key: ModelKey, sim: Sim)] = []
        private(set) var transitions = 0
        private(set) var violation: (trace: [Ev], messages: [String])?

        func add(_ slice: [(key: ModelKey, sim: Sim)], transitions count: Int, violation new: (trace: [Ev], messages: [String])?) {
            lock.lock()
            defer { lock.unlock() }
            found.append(contentsOf: slice)
            transitions += count
            // The same sequence whichever worker finds it: the smallest.
            if let new, violation == nil || new.trace.map(\.rawValue).lexicographicallyPrecedes(violation!.trace.map(\.rawValue)) {
                violation = new
            }
        }
    }

    static func explore(depth limit: Int, cap: Int, keeping: Bool = false) -> Result {
        let started = Date()
        var result = Result()
        var seen: Set<ModelKey> = []
        var frontier = [Sim.started()]
        seen.insert(key(frontier[0]))
        if keeping { result.reached = frontier }
        var depth = 0
        let workers = max(min(ProcessInfo.processInfo.activeProcessorCount, 16), 1)
        while !frontier.isEmpty, depth < limit {
            depth += 1
            let gather = Gather()
            let level = frontier
            let known = seen
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var mine: [(key: ModelKey, sim: Sim)] = []
                var local: Set<ModelKey> = []
                var count = 0
                var violation: (trace: [Ev], messages: [String])?
                var index = worker
                while index < level.count {
                    let sim = level[index]
                    index += workers
                    for ev in Ev.allCases {
                        var copy = sim
                        guard copy.apply(ev) else { continue }
                        count += 1
                        if !copy.violations.isEmpty {
                            violation = (copy.trace, copy.violations)
                            continue
                        }
                        let k = key(copy)
                        if !known.contains(k), local.insert(k).inserted { mine.append((k, copy)) }
                    }
                }
                gather.add(mine, transitions: count, violation: violation)
            }
            result.transitions += gather.transitions
            if let violation = gather.violation {
                result.violation = violation
                result.states = seen.count
                result.seconds = Date().timeIntervalSince(started)
                return result
            }
            // The state kept for a key is the one with the smallest trace, so
            // that a run does not depend on which worker came first.
            let ordered = gather.found.sorted { $0.sim.trace.map(\.rawValue).lexicographicallyPrecedes($1.sim.trace.map(\.rawValue)) }
            var next: [Sim] = []
            for entry in ordered where seen.insert(entry.key).inserted { next.append(entry.sim) }
            if keeping { result.reached.append(contentsOf: next) }
            result.maxDepth = depth
            frontier = next
            if seen.count > cap { break }
        }
        result.states = seen.count
        result.seconds = Date().timeIntervalSince(started)
        return result
    }
}

// MARK: The tests

struct MediaModelTests {
    @Test func everySequenceHoldsTheInvariantsAndTheOracles() {
        let result = Explorer.explore(depth: ModelLimits.depth, cap: ModelLimits.stateCap)
        if let violation = result.violation {
            Issue.record("\(violation.messages.joined(separator: "; "))\n  after \(violation.trace.map { "\($0)" }.joined(separator: ", "))")
        }
        print("media model: depth \(result.maxDepth), \(result.states) states, \(result.transitions) transitions, \(String(format: "%.2f", result.seconds)) s")
        #expect(result.violation == nil)
        #expect(result.maxDepth == ModelLimits.depth)
    }
}

// MARK: The parser's vectors

/// What the model feeds as frames is what the parser reads of a dump: the
/// vectors below are dump texts and the facts the machine's state takes of
/// them, so that the frames of the model and the parser cannot drift apart.
struct MediaParserVectorTests {
    private static func dump(uptime: String, state: String, position: Int, updated: Int, title: String) -> String {
        """
        \(uptime)
        MEDIA SESSION SERVICE (dumpsys media_session)

        User Records:
          Record for full_user=0
            Media button session is com.example.a/A (userId=0)
            Sessions Stack - have 1 sessions:
              A com.example.a/A (userId=0)
                ownerPid=2345, ownerUid=10123, userId=0
                package=com.example.a
                launchIntent=null
                mediaButtonReceiver=null
                active=true
                flags=3
                rating type=0
                controllers: 1
                state=PlaybackState {state=\(state), position=\(position), buffered position=0, speed=\(state.hasPrefix("PLAYING") ? "1.0" : "0.0"), updated=\(updated), actions=823, custom actions=[], active item id=-1, error=null}
                audioAttrs=AudioAttributes: usage=USAGE_MEDIA content=CONTENT_TYPE_MUSIC flags=0x0 tags= bundle=null
                volumeType=LOCAL, controlType=2, max=15, current=7
                metadata: size=3, description=\(title), Probe, Album
                queueTitle=null, size=0

        Audio playback (lastly played comes first)
          uid=10123 packages=com.example.a
        """
    }

    private func read(_ text: String) throws -> (session: MediaSession, uptimeMs: Int64?) {
        let parsed = MediaSessionDump.parse(text)
        let chosen = try #require(parsed.chosen)
        return (chosen.session, parsed.elapsedMs)
    }

    @Test func aTimestampedPlayingSessionIsCarriedForwardByTheUptime() throws {
        let (session, uptime) = try read(Self.dump(uptime: "5.50 9.0", state: "PLAYING(3)", position: 10_000, updated: 500, title: "T"))
        #expect(uptime == 5_500 && session.updatedMs == 500 && session.positionMs == 10_000)
        var state = MediaState()
        state.update(session: session, uptimeMs: uptime, at: 100)
        state.apply(.outputStarted, at: 100)
        #expect(state.positionSeconds(at: 100) == 15)
        #expect(state.positionSeconds(at: 102) == 17)
    }

    @Test func aMetadataOnlyReadingOfTheSameSessionKeepsThePositionOnItsWay() throws {
        let first = try read(Self.dump(uptime: "5.50 9.0", state: "PLAYING(3)", position: 10_000, updated: 500, title: "T"))
        let second = try read(Self.dump(uptime: "7.50 9.0", state: "PLAYING(3)", position: 10_000, updated: 500, title: "T2"))
        var state = MediaState()
        state.update(session: first.session, uptimeMs: first.uptimeMs, at: 100)
        state.apply(.outputStarted, at: 100)
        // The same timestamped position read two seconds later is the same
        // position: it neither jumps back nor counts the time twice.
        state.update(session: second.session, uptimeMs: second.uptimeMs, at: 102)
        #expect(state.positionSeconds(at: 102) == 17)
        #expect(state.session?.title == "T2")
        // And a reading with no uptime at all does not move it backward.
        state.update(session: second.session, uptimeMs: nil, at: 104)
        let later = try #require(state.positionSeconds(at: 104))
        #expect(later >= 17 && later <= 19.001)
    }

    @Test func aPausedSessionStandsStillWhateverTheUptime() throws {
        let (session, uptime) = try read(Self.dump(uptime: "50.00 90.0", state: "PAUSED(2)", position: 20_000, updated: 500, title: "T"))
        var state = MediaState()
        state.update(session: session, uptimeMs: uptime, at: 100)
        #expect(state.positionSeconds(at: 100) == 20)
        #expect(state.positionSeconds(at: 700) == 20)
    }

    @Test func aBufferingSessionIsAWaitAndStandsStill() throws {
        let (session, uptime) = try read(Self.dump(uptime: "5.50 9.0", state: "BUFFERING(6)", position: 8_000, updated: 500, title: "T"))
        #expect(AndroidPlayback.isWaiting(session.state))
        var state = MediaState()
        state.update(session: session, uptimeMs: uptime, at: 100)
        state.apply(.outputStarted, at: 100)
        #expect(state.positionSeconds(at: 100) == state.positionSeconds(at: 110))
    }
}

// MARK: Merged delivery

/// The runtime's audio facts are levels: a slow receiver sees a level change
/// only if the level differs when it looks, so a pair that undoes itself may
/// arrive as nothing. The machine gives the same result either way.
struct MediaMergedDeliveryTests {
    /// A pair of events that, from a state at the level it needs, ends at the
    /// level it began at.
    private static func pairs(for sim: Sim) -> [(Ev, Ev)] {
        var pairs: [(Ev, Ev)] = []
        let media = sim.machine.media
        if sim.machine.guestRunning {
            // The output-wide silence is the level the runtime reports; a
            // silence that is gone when the receiver looks leaves no trace.
            // The other way round it does: what sounded for a moment is on
            // the card, and a stream that stops and starts again is a
            // history (a start after an interruption's pause says the
            // player resumed on its own).
            if !media.output.silent { pairs.append((.silence, .sound)) }
        }
        return pairs
    }

    /// What the machine answers to the questions that follow a delivery.
    private static func answers(_ sim: Sim) -> [String] {
        var out = [Explorer.key(sim).text.replacingOccurrences(of: #"pv(true|false)"#, with: "", options: .regularExpression)]
        for probe in [Ev.routeLost, .intBegan, .cmdToggle, .cmdNext, .enterBackground, .cmdSkip] {
            var copy = sim
            copy.previous = nil
            let applied = copy.apply(probe)
            out.append("\(probe):\(applied):\(copy.dispatched.map { "\($0.0)" }):\(copy.violations)")
            out.append(Explorer.key(copy).text.replacingOccurrences(of: #"pv(true|false)"#, with: "", options: .regularExpression))
        }
        return out
    }

    @Test func aPairOfLevelChangesThatUndoItselfChangesNothingWhetherOrNotItArrives() {
        let result = Explorer.explore(depth: 4, cap: ModelLimits.stateCap, keeping: true)
        var compared = 0
        for base in result.reached {
            for (first, second) in Self.pairs(for: base) {
                var merged = base
                var unmerged = base
                guard unmerged.apply(first), unmerged.apply(second), unmerged.violations.isEmpty else { continue }
                merged.previous = nil
                unmerged.previous = nil
                compared += 1
                let expected = Self.answers(merged)
                let actual = Self.answers(unmerged)
                if expected != actual {
                    Issue.record("""
                        \(first) then \(second) differs from nothing after \(base.trace.map { "\($0)" }.joined(separator: ", "))
                        merged:   \(expected)
                        unmerged: \(actual)
                        """)
                    return
                }
            }
        }
        #expect(compared > 1000)
    }
}

// MARK: Sequences the model found

/// Each test replays a sequence the bounded search once reported, through the
/// same harness (every invariant and oracle runs at each step), and states
/// what the sequence shows.
struct MediaModelFoundTests {
    private func replay(_ events: [Ev]) -> Sim {
        var sim = Sim.started()
        for event in events {
            let applied = sim.apply(event)
            #expect(applied, "\(event) was not applicable")
        }
        #expect(sim.violations.isEmpty, "\(sim.violations)")
        return sim
    }

    private func pauses(_ sim: Sim) -> Int { sim.dispatched.filter { $0.0 == .pause || $0.0 == .stop }.count }

    @Test func aWaitingSessionKeepsItsEvidenceThroughASilence() {
        // BUFFERING is silent as a matter of course: the silence says nothing
        // of the wait, and a route lost then still pauses it.
        let sim = replay([.aBuffer, .silence, .routeLost])
        #expect(pauses(sim) == 1)
    }

    @Test func aSilenceThatIsGoneBeforeTheReceiverLooksLeavesTheEvidence() {
        let sim = replay([.aPlay, .silence, .sound, .routeLost])
        #expect(pauses(sim) == 1)
    }

    @Test func aSilenceMasksTheEvidenceOfAFrameUntilTheSoundReturns() {
        let sim = replay([.aPlay, .silence, .routeLost])
        #expect(pauses(sim) == 0)
    }

    @Test func aGuestThatEndsWhileItsResumeReturnsLeavesNoMarker() {
        let sim = replay([.enterBackground, .enterForeground, .end])
        #expect(!sim.world.marker)
    }

    @Test func aWaitThatTheFrameRepeatsTenMinutesLaterRenewsNothing() {
        let sim = replay([.aBuffer, .wait700, .aBuffer, .intBegan])
        #expect(pauses(sim) == 0)
        let routeLost = replay([.aBuffer, .wait700, .aBuffer, .routeLost])
        #expect(pauses(routeLost) == 0)
    }

    @Test func aFrameReadOfAGuestThatIsPausedForSpaceIsNoEvidenceWhenItRunsAgain() {
        let first = replay([.beginSpace, .aPlay, .spaceRunning, .routeLost])
        #expect(pauses(first) == 0)
        let second = replay([.aPlay, .beginSpace, .spaceRunning, .routeLost])
        #expect(pauses(second) == 0)
    }

    @Test func aGraceThatAChangedSessionShortensPastNowEndsAtOnce() {
        let sim = replay([.aBuffer, .started, .stopped, .enterBackground, .wait15, .aPlay])
        guard case .backgroundMedia(.inGrace(_, let duration), _) = sim.machine.run else {
            Issue.record("not in a grace: \(sim.machine.run)")
            return
        }
        #expect(duration == 10)
        let due = sim.world.timers[.grace]?.due
        #expect(due != nil && due! <= sim.now + 1e-9)
    }

    @Test func aToggleOfASessionThatOffersNoPauseDoesNotMakeThePausePersonal() {
        // Nothing was paused by the person: the interruption's own Pause is
        // what its end undoes.
        let sim = replay([.aStopOnly, .started, .cmdToggle, .aPlay, .intBegan, .intEndedYes])
        #expect(sim.dispatched.last?.0 == .play)
    }

    @Test func aToggleOfAnOutputThatIsSilentAsksForThePlay() {
        let sim = replay([.aPlay, .started, .silence, .cmdToggle])
        #expect(sim.dispatched.last?.0 == .play)
    }

    @Test func togglingTheSpacePauseFasterThanTheGuestWakesAsksForNoMoreThanTheBound() {
        var sim = Sim.started()
        for event in [Ev.enterBackground, .enterForeground, .beginSpace, .resumeSpace] {
            let applied = sim.apply(event)
            #expect(applied)
        }
        #expect(sim.machine.resumesInFlight == 2)
        // A third resume cannot be asked for: the pause does not begin.
        _ = sim.apply(.beginSpace)
        #expect(!sim.machine.isSpacePaused)
        #expect(sim.machine.resumesInFlight <= BackgroundMediaMachine.resumeBound)
        #expect(sim.violations.isEmpty, "\(sim.violations)")
    }
}
