// SPDX-License-Identifier: GPL-2.0-or-later

import AVFAudio
import AndariumCore
import Foundation
import GuestHostCore
import UIKit

/// The bound on the GPU hold at the background edge: a timer of its own, off
/// the main thread, that takes the hold by itself when the edge's own path has
/// not (the edge waits for Android's screen to go off, and the main thread may
/// be busy meanwhile, and the ordinary hold waits for a camera's video to end).
/// Whichever comes first takes the hold; the one that comes second finds it
/// taken, and the runtime answers a hold that finds the gate held with what the
/// first found. The bound stays armed until the ordinary hold has returned, so
/// the deadline holds through the camera's wait, and it takes the hold under
/// the lock that `withdraw` takes: a release that follows a withdrawal is the
/// last word, however late the timer ran.
nonisolated final class GuestGPUHoldBound: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private let hold: @Sendable () -> Void

    /// `hold` takes the hold at once, with no wait for a running camera video.
    init(hold: @escaping @Sendable () -> Void = { _ = kernarium_runtime_loader_set_gpu_hold(2) }) {
        self.hold = hold
    }

    /// Takes the hold in `seconds` unless it was withdrawn first.
    func arm(after seconds: TimeInterval) {
        let mine = lock.withLock { () -> Int in
            generation += 1
            return generation
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(seconds, 0)) { [self] in
            // The check and the hold are one step: a withdrawal waits for a
            // hold that is under way, and one that came first takes nothing.
            lock.withLock {
                guard generation == mine else { return }
                hold()
            }
        }
    }

    /// The hold was taken or released by the edge's own path: the bound has
    /// nothing left to do. A hold of the bound that is under way finishes
    /// first.
    func withdraw() {
        lock.withLock { generation += 1 }
    }
}

/// Which guest run the host's queued runtime work belongs to. The runtime's
/// calls wait their turn on one serial queue, and a run can end, and another
/// begin, while work for the first still waits: work that carries the run it
/// was asked for starts only if that run still stands, so that a write-back or
/// a trim meant for one guest never reaches the guest that replaced it.
nonisolated final class GuestRunOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var run = 0

    /// The run that stands now.
    var current: Int { lock.withLock { run } }

    /// A run began, ended or restarted: work asked for before it is not for
    /// what stands after it.
    func advance() { lock.withLock { run += 1 } }

    /// Whether work asked for `run` may start.
    func owns(_ run: Int) -> Bool { lock.withLock { self.run == run } }
}

/// The numbering of the page-cache trim requests: only the latest is carried
/// on by a retry.
nonisolated final class TrimRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0

    func next() -> Int { lock.withLock { latest += 1; return latest } }
    func isCurrent(_ request: Int) -> Bool { lock.withLock { latest == request } }
}

/// Timers on the system's clock, and the background task that keeps the
/// process scheduled while the policy waits on iOS.
@MainActor
final class LivePauseTimers: PauseTimers {
    @MainActor
    private final class Assertion: PauseTimerHandle {
        let assertion: PauseTaskAssertion
        init(name: String) { assertion = PauseTaskAssertion(named: name) }
        func cancel() { assertion.end() }
    }

    private let system = SystemPauseTimers()

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        system.schedule(after: seconds, action)
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle {
        Assertion(name: name)
    }
}

/// What keeping Android's media playing does to the guest and the host, on the
/// real runtime. The policy asks in the order `PauseController` carries out;
/// the calls that wait for the guest run on the queue of the other waiting
/// runtime calls.
@MainActor
final class LiveMediaEffects: MediaBackgroundEffects {
    /// Android's screen is polled this often while the edge waits for it.
    private static let displayPoll: TimeInterval = 0.02

    private let queue: DispatchQueue
    private let bound: GuestGPUHoldBound
    private let owner: GuestRunOwner
    /// The runtime's page-cache trimming, which may wait for the guest's
    /// console.
    private let trimming: @Sendable (Bool) -> Int32
    /// How long after a refusal the trim is asked again, and how often.
    private let retryDelay: DispatchTimeInterval
    private let attempts: Int
    /// Tells a request from the one that replaced it, so that a retry of the
    /// first does not undo the second.
    private let requests = TrimRequests()
    /// Closes the microphone (true) or gives it back as the person's switch
    /// says (false).
    private let microphone: @MainActor (Bool) -> Void
    /// Sends a command through the media channel, which is made after the
    /// controller this serves.
    var dispatch: @MainActor (AndroidMediaOp, String) -> Void = { _, _ in }
    /// Closes the Picture in Picture window, which the runtime owns.
    var stopWindow: @MainActor () -> Void = {}

    init(
        queue: DispatchQueue, bound: GuestGPUHoldBound, owner: GuestRunOwner = GuestRunOwner(),
        trimming: @escaping @Sendable (Bool) -> Int32 = { kernarium_runtime_loader_set_page_cache_trimming($0 ? 1 : 0) },
        retryDelay: DispatchTimeInterval = .seconds(1), attempts: Int = 5,
        microphone: @escaping @MainActor (Bool) -> Void
    ) {
        self.queue = queue
        self.bound = bound
        self.owner = owner
        self.trimming = trimming
        self.retryDelay = retryDelay
        self.attempts = attempts
        self.microphone = microphone
    }

    func armGuestGPUHold(after seconds: TimeInterval) {
        bound.arm(after: seconds)
    }

    var guestDisplayActive: Bool? {
        let answer = kernarium_runtime_loader_guest_display_active()
        return answer < 0 ? nil : answer != 0
    }

    func pressPowerKey() {
        kernarium_runtime_loader_send_key(GuestKey.power.rawValue, 1)
        kernarium_runtime_loader_send_key(GuestKey.power.rawValue, 0)
    }

    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool {
        while true {
            if kernarium_runtime_loader_guest_display_active() == 0 { return true }
            if DispatchTime.now() >= deadline { return false }
            Thread.sleep(forTimeInterval: Self.displayPoll)
        }
    }

    func setPageCacheTrimming(_ enabled: Bool) {
        // It may wait for the guest's console: behind any write-back or
        // quiesce already asked for, and off the main actor. It is for the
        // run that asked, and does nothing for one that replaced it, except
        // that the final "off" of a run that ended still reaches the runtime.
        // A refusal is asked again (the guest refuses while it is busy, and a
        // guest left awake in front would go on trimming): until the guest
        // applies it, the attempts are used up, the run ends or another
        // request replaces this one.
        attemptTrimming(enabled, run: owner.current, request: requests.next(), attempt: 1)
    }

    private func attemptTrimming(_ enabled: Bool, run: Int, request: Int, attempt: Int) {
        let owner = owner
        let trimming = trimming
        let requests = requests
        let queue = queue
        let delay = retryDelay
        let attempts = attempts
        queue.async { [weak self] in
            // Trimming on is for the run that asked. Trimming off is the
            // state of a guest in front, and the runtime remembers the last
            // request: the final one of a run that ended must reach it once,
            // or a later restart in front would apply the stale "on". A newer
            // request of any run replaces it.
            guard owner.owns(run) || (!enabled && attempt == 1), requests.isCurrent(request) else { return }
            let result = trimming(enabled)
            print("Andarium: guest page-cache trimming \(enabled ? "on" : "off") (\(result))")
            guard result != 0, attempt < attempts else { return }
            queue.asyncAfter(deadline: .now() + delay) {
                self?.attemptTrimming(enabled, run: run, request: request, attempt: attempt + 1)
            }
        }
    }

    func setBackgroundThrottle(_ enabled: Bool) {
        let changed = kernarium_runtime_loader_set_background_throttle(enabled ? 1 : 0)
        print("Andarium: guest vCPUs \(enabled ? "throttled" : "restored") (\(changed) thread(s))")
    }

    func setMicrophoneClosed(_ closed: Bool) {
        microphone(closed)
    }

    func setAudioBackground(_ mode: AudioBackground) {
        let result = kernarium_runtime_loader_set_audio_background(Int32(mode.rawValue))
        print("Andarium: guest sound \(mode) (\(result))")
    }

    func stopPictureInPicture() {
        stopWindow()
    }

    func dispatchMedia(_ op: AndroidMediaOp, package: String) {
        dispatch(op, package)
    }
}

/// The guest's sound, as the runtime reports it, for the policy. The runtime's
/// events are hints and its state is one query away: each hint, and each edge
/// the policy decides at, reads the state and gives the policy what changed
/// since it last did. A hint that a busy main queue delayed past a newer one
/// therefore does no harm, and a handler set late learns the state at once.
@MainActor
final class AudioActivityBridge {
    private let tell: @MainActor (AudioEvent) -> Void
    private var stream = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED)
    private var silence = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND)
    private let query: @MainActor () -> (stream: Int32, silence: Int32)?

    /// `query` is the runtime's `get_audio_activity` unless a test says
    /// otherwise.
    init(
        query: @escaping @MainActor () -> (stream: Int32, silence: Int32)? = AudioActivityBridge.runtimeState,
        tell: @escaping @MainActor (AudioEvent) -> Void
    ) {
        self.query = query
        self.tell = tell
    }

    static func runtimeState() -> (stream: Int32, silence: Int32)? {
        var stream: Int32 = 0
        var silence: Int32 = 0
        guard kernarium_runtime_loader_audio_activity(&stream, &silence) == 0 else { return nil }
        return (stream, silence)
    }

    /// Receives the runtime's events, which the loader delivers on the main
    /// queue in the order they happened.
    func install() {
        kernarium_runtime_loader_set_audio_activity_handler { @Sendable [weak self] _, _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        sync()
    }

    func uninstall() {
        kernarium_runtime_loader_set_audio_activity_handler(nil)
    }

    /// A new guest run: the output starts from nothing.
    func reset() {
        stream = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED)
        silence = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND)
    }

    /// Reads the output's state and tells the policy what changed. The stream
    /// first and then the silence, so that a sound after a start is a sound
    /// of a running stream.
    func sync() {
        guard let state = query() else { return }
        if state.stream != stream {
            stream = state.stream
            switch state.stream {
            case Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STARTED): tell(.outputStarted)
            case Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STOPPED): tell(.outputStopped)
            default: tell(.outputReleased)
            }
        }
        if state.silence != silence {
            silence = state.silence
            tell(state.silence == Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SILENT) ? .silence : .sound)
        }
    }
}

/// What iOS says about the audio session that the policy needs: an
/// interruption beginning and ending (with the system's advice), and the
/// route's old device going away. The runtime's output does not relay them; the
/// application observes them here.
@MainActor
final class AudioSessionObserver {
    private let tell: @MainActor (AudioEvent) -> Void
    private var observers: [NSObjectProtocol] = []

    init(tell: @escaping @MainActor (AudioEvent) -> Void) {
        self.tell = tell
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: session, queue: .main) { notification in
                MainActor.assumeIsolated { body(notification) }
            })
        }
        if #available(iOS 27.0, *) {
            // An interruption is the session becoming inactive with an
            // interruption context; the system's advice to resume follows
            // as its own notification.
            observe(AVAudioSession.didBecomeInactiveNotification) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                if context?.interruptionContext != nil { self?.tell(.interruptionBegan) }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                self?.tell(.interruptionEnded(shouldResume: context?.recommendation == .shouldResume))
            }
        } else {
            Self.observeLegacyInterruption(observe: observe, tell: tell)
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)
                .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0.uintValue) }
            if reason == .oldDeviceUnavailable { self?.tell(.routeLost) }
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Before iOS 27 one notification says both: its type, and on its end the
    /// advice in its options.
    @available(iOS, deprecated: 27.0)
    private static func observeLegacyInterruption(
        observe: (Notification.Name, @escaping @MainActor (Notification) -> Void) -> Void,
        tell: @escaping @MainActor (AudioEvent) -> Void
    ) {
        observe(AVAudioSession.interruptionNotification) { notification in
            guard let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)
                .flatMap({ AVAudioSession.InterruptionType(rawValue: $0.uintValue) })
            else { return }
            switch type {
            case .began:
                tell(.interruptionBegan)
            case .ended:
                let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)
                    .map { AVAudioSession.InterruptionOptions(rawValue: $0.uintValue) } ?? []
                tell(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
            @unknown default:
                break
            }
        }
    }
}
