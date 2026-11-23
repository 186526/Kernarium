// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// What the host's audio output does while Andarium is out of the foreground
/// (`set_audio_background` of the runtime).
public enum AudioBackground: Int, Sendable {
    /// In the foreground: the output plays and releases as it always has.
    case front = 0
    /// Paused at the edge: the output plays nothing and releases the audio
    /// session, so that iOS suspends the application even if a quiesce failed
    /// and Android kept sounding.
    case paused = 1
    /// Media kept: the output keeps the audio session active across a stream
    /// release until the guest is quiesced, and claims it again at once when
    /// a remote Play arrives.
    case media = 2
}

/// What keeping Android's media playing does to the guest and the host,
/// behind one seam so the policy is tested without the runtime. It is the
/// media phase's addition to `PauseEffects`, whose calls it uses beside these
/// in the order `PauseController` asks. The runtime calls run on the serial
/// queue the application owns.
@MainActor
public protocol MediaBackgroundEffects: AnyObject {
    /// Arms a bound on the GPU hold the edge takes: the hold lands by itself
    /// this many seconds after the call, from a timer off the main thread,
    /// unless it was taken or released first. A screen that is still drawing
    /// when the hold lands leaves its threads waiting on a GPU that does not
    /// answer, so the hold waits for the screen to go off, and this bound is
    /// what the wait cannot delay. Releasing the hold withdraws the bound.
    func armGuestGPUHold(after seconds: TimeInterval)
    /// Whether Android's display is on, or nil when the runtime cannot say.
    var guestDisplayActive: Bool? { get }
    /// Presses and releases Android's power key, which turns its screen off
    /// or on.
    func pressPowerKey()
    /// Waits until `deadline` for the display to go off and returns whether it
    /// did. The wait ends at once when it is off already.
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool
    /// Asks the guest to trim its page cache while it runs unseen.
    func setPageCacheTrimming(_ enabled: Bool)
    /// Runs the guest's vCPUs at the system's background priority while it
    /// runs unseen.
    func setBackgroundThrottle(_ enabled: Bool)
    /// Closes the guest's microphone while it runs unseen: the guest records
    /// silence. `false` restores what the person's switch says.
    func setMicrophoneClosed(_ closed: Bool)
    func setAudioBackground(_ mode: AudioBackground)
    /// Asks Android's media session of `package` for `op`. The package names
    /// the session the host chose, so the command reaches it and no other.
    func dispatchMedia(_ op: AndroidMediaOp, package: String)
}

/// A timer or an assertion that can be withdrawn.
@MainActor
public protocol PauseTimerHandle: AnyObject {
    func cancel()
}

/// The clock of the media phase: timers on a monotonic clock, and the
/// assertion that keeps the process scheduled while the policy waits on iOS.
/// A test supplies its own and moves time by hand.
@MainActor
public protocol PauseTimers: AnyObject {
    /// Runs `action` once, `seconds` from now, on the main actor.
    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle
    /// Keeps the process scheduled (a background task) until the handle is
    /// cancelled, or iOS expires it.
    func keepScheduled(named name: String) -> any PauseTimerHandle
}

/// Timers on the system's continuous clock. It begins no background task:
/// the application passes its own `PauseTimers` where it has one.
@MainActor
public final class SystemPauseTimers: PauseTimers {
    @MainActor
    private final class Handle: PauseTimerHandle {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }

    public init() {}

    public func schedule(
        after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void
    ) -> any PauseTimerHandle {
        let handle = Handle()
        handle.task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(seconds, 0)))
            guard !Task.isCancelled else { return }
            action()
        }
        return handle
    }

    public func keepScheduled(named name: String) -> any PauseTimerHandle {
        Handle()
    }
}

/// What the media phase of `PauseController` reads and does, handed over when
/// the application builds the controller.
@MainActor
public struct MediaBackground {
    public var effects: any MediaBackgroundEffects
    public var timers: any PauseTimers
    /// The guest's background mode, read at each edge and each command.
    public var mode: () -> BackgroundMode
    /// What the run is doing, for the rule's first condition.
    public var run: () -> MediaRunConditions
    /// Seconds on a monotonic clock, the one `MediaState` is given.
    public var now: () -> Double

    public init(
        effects: any MediaBackgroundEffects, timers: any PauseTimers = SystemPauseTimers(),
        mode: @escaping () -> BackgroundMode, run: @escaping () -> MediaRunConditions,
        now: @escaping () -> Double = { MonotonicClock.continuousSeconds() }
    ) {
        self.effects = effects
        self.timers = timers
        self.mode = mode
        self.run = run
        self.now = now
    }
}

/// A command of the person's (or the system's) waiting for a guest that cannot
/// be asked yet. It names the session it was given for and what it asks, and
/// is resolved against the media the host knows at the time it goes out.
struct PendingCommand: Equatable, Sendable {
    var command: RemoteCommand
    var package: String
}

/// The media phase's bookkeeping, owned by `PauseController`.
@MainActor
struct MediaPhaseState {
    /// The grace period's timer and the assertion that keeps the process
    /// scheduled while it runs, and when the media was lost and how long the
    /// period lasts, so that a change of its length counts from the loss.
    var grace: Grace?
    /// Looks at the rule again when the output's verdict next changes by
    /// itself.
    var recheck: (any PauseTimerHandle)?
    /// A Play, or another command, that resumed a paused guest in the
    /// background and waits for the output to start.
    var remote: Remote?
    /// Bumped each time a remote resume begins or is dropped, so that a late
    /// completion of one that was dropped does nothing.
    var remoteGeneration = 0
    /// Bumped when a guest run begins, ends or restarts: what was asked of one
    /// guest is not asked of another.
    var runGeneration = 0
    /// The vCPU throttle and page-cache trimming are applied.
    var measuresApplied = false
    /// Android's screen was turned off here, so it is turned on at the return.
    var screenTurnedOff = false
    /// The microphone was closed here, so it is restored at the return.
    var microphoneClosed = false
    var audio = AudioBackground.front
    /// The playing session that the interruption now under way paused, so
    /// that its end may play it again.
    var recovery: Recovery?
    /// The end of an interruption that waits, in case another one begins at
    /// once (`PauseController.interruptionSettle`).
    var recoveryTimer: (any PauseTimerHandle)?

    @MainActor
    struct Grace {
        var timer: any PauseTimerHandle
        var hold: any PauseTimerHandle
        var lossAt: Double
        var duration: TimeInterval
    }

    struct Recovery: Equatable {
        var package: String
        var run: Int
        /// The interruption ended and the system advised resuming, but the
        /// guest was still coming back: Play goes out when it is.
        var ended = false
    }

    @MainActor
    struct Remote {
        var generation: Int
        var hold: any PauseTimerHandle
        /// The guest is back and the commands have been sent.
        var resumed = false
        /// The output started before the guest's resume finished.
        var startedEarly = false
        var wait: (any PauseTimerHandle)?
        /// Commands that arrived while the guest was still resuming.
        var queued: [PendingCommand]
    }
}
