// SPDX-License-Identifier: GPL-2.0-or-later

import BackgroundTasks
import Combine
import Foundation
import GuestHostCore

/// Where a kept-running job stands against its time limit. The system wants
/// progress from a continued task, and the job's only measurable progress is
/// the time it has used. The time is a reading of the monotonic clock
/// (`MonotonicClock.continuousSeconds`, in seconds), so that a change of the
/// device's clock changes neither the time used nor the limit.
struct BackgroundJobTimeline: Equatable {
    let started: TimeInterval
    let limit: TimeInterval

    var end: TimeInterval { started + limit }

    func elapsed(at now: TimeInterval) -> TimeInterval {
        min(max(now - started, 0), limit)
    }

    func remaining(at now: TimeInterval) -> TimeInterval {
        limit - elapsed(at: now)
    }

    func isOver(at now: TimeInterval) -> Bool { remaining(at: now) <= 0 }

    /// Whole seconds used, held below the total until the job is over so the
    /// system never sees it finished before it is.
    func completedUnits(at now: TimeInterval) -> Int64 {
        let seconds = Int64(elapsed(at: now))
        return isOver(at: now) ? Int64(limit) : min(seconds, Int64(limit) - 1)
    }

    var totalUnits: Int64 { Int64(limit) }

    /// What the system's progress card says about the time left, in the
    /// application's words.
    func subtitle(at now: TimeInterval, words: BackgroundJobWords) -> String {
        let minutes = Int((remaining(at: now) / 60).rounded(.up))
        return minutes <= 0 ? words.finishing : words.minutesLeft(minutes)
    }
}

/// What the job's task card says. The application supplies the words, in its
/// own language: the card is the system's, and it shows what the job gives it.
struct BackgroundJobWords {
    /// The card's title for the guest the job keeps running.
    let title: (_ guestName: String) -> String
    /// The card's subtitle when the task is requested, before iOS starts it.
    let requested: (_ limitMinutes: Int) -> String
    /// The subtitle while the task runs, with the whole minutes left (at
    /// least one).
    let minutesLeft: (_ minutes: Int) -> String
    /// The subtitle once the time is up and the task is finishing.
    let finishing: String
}

/// What the job tells the policy that depends on it when the job ends.
@MainActor
protocol BackgroundJobEnding: AnyObject {
    func jobDidEnd()
}

/// The continued task iOS hands the job, as far as the job uses it. The
/// system's task conforms; the unit tests give the job their own.
@MainActor
protocol BackgroundJobTask: AnyObject {
    var progress: Progress { get }
    var title: String { get }
    /// What to do when iOS ends the task before the job does.
    func onExpiration(_ handler: @escaping () -> Void)
    func updateTitle(_ title: String, subtitle: String)
    func setTaskCompleted(success: Bool)
}

extension BGContinuedProcessingTask: BackgroundJobTask {
    func onExpiration(_ handler: @escaping () -> Void) {
        expirationHandler = handler
    }
}

/// What the job asks of iOS's task scheduler.
@MainActor
protocol BackgroundJobScheduling {
    /// Registers the handler iOS calls, on the main actor, when it starts the
    /// task of `identifier`. Returns whether iOS took the registration.
    func register(
        identifier: String,
        started: @escaping @MainActor (any BackgroundJobTask) -> Void
    ) -> Bool
    /// Asks iOS to start a task. iOS answers later, and `refused` is called,
    /// on the main actor, if the answer is no.
    func submit(
        identifier: String,
        title: String,
        subtitle: String,
        refused: @escaping @MainActor (Error) -> Void
    )
    func cancelRequest(identifier: String)
}

/// The real scheduler.
@MainActor
struct SystemBackgroundJobScheduler: BackgroundJobScheduling {
    func register(
        identifier: String,
        started: @escaping @MainActor (any BackgroundJobTask) -> Void
    ) -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: identifier,
            using: nil
        ) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            // The handler runs on a system queue; the job lives on the main
            // actor. The task is a reference the system gives for this use.
            nonisolated(unsafe) let handed = continued
            DispatchQueue.main.async {
                MainActor.assumeIsolated { started(handed) }
            }
        }
    }

    func submit(
        identifier: String,
        title: String,
        subtitle: String,
        refused: @escaping @MainActor (Error) -> Void
    ) {
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: title,
            subtitle: subtitle
        )
        request.strategy = .fail
        guard #available(iOS 27.0, *) else {
            // Before iOS 27 the request is submitted on the calling thread and
            // a refusal is thrown at once.
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                refused(error)
            }
            return
        }
        // iOS 27 submits off the calling thread and reports later, possibly
        // after it has already started the task.
        nonisolated(unsafe) let handed = request
        DispatchQueue.global(qos: .userInitiated).async {
            BGTaskScheduler.shared.submitTaskRequest(handed) { error in
                guard let error else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { refused(error) }
                }
            }
        }
    }

    func cancelRequest(identifier: String) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
}

/// The job a user starts to keep their guest working while the application is in
/// the background: one iOS continued processing task, submitted on the user's tap,
/// for a time they chose. It ends when the time is up, when the user stops it
/// or iOS does, or when the guest's run ends, and then reports to the policy
/// that decides what the guest does next. It asks for no GPU: iOS offers none
/// to this task on every device, and the guest's GPU requests wait meanwhile.
///
/// The job belongs to one run of a guest. A run that is over, whether the
/// guest powered off, failed to start or kept restarting, has nothing left to
/// keep, and a job that outlived it would hold a dead application in the
/// background for the rest of its time.
@MainActor
final class BackgroundJob: ObservableObject {
    /// What the application decides about its job: the task's identifier, which
    /// the application's `BGTaskSchedulerPermittedIdentifiers` must permit, the
    /// card's words, and the limit a job has until its owner chooses one.
    struct Configuration {
        let identifier: String
        /// Starts each line the job prints.
        let logPrefix: String
        let words: BackgroundJobWords
        let defaultLimitMinutes: Int
    }

    enum State: Equatable {
        case idle
        /// Submitted; iOS has not yet started it.
        case submitted
        case running(BackgroundJobTimeline)
    }

    @Published private(set) var state = State.idle
    /// Told when the job ends.
    weak var delegate: (any BackgroundJobEnding)?

    /// Runs `action` on the main actor once `seconds` have passed.
    typealias Later = (_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Void

    /// How long iOS has to deliver the launch of a request the job withdrew
    /// while it waited. The launch comes within moments of a request that
    /// iOS starts at all, and one that is not here by then never will be.
    static let handoffGrace: TimeInterval = 3

    let configuration: Configuration
    private let scheduler: any BackgroundJobScheduling
    private let clock: () -> TimeInterval
    private let later: Later
    private var registered = false
    private var submissions = 0
    private var task: (any BackgroundJobTask)?
    private var ticker: Timer?
    private var lastSubtitleMinutes = Int.max
    private var pendingLimitMinutes: Int
    /// The request the job withdrew while it waited for iOS: its launch may
    /// still arrive, and the one launch handler cannot tell it from the launch
    /// of a request made after it. Until it arrives, or the grace has passed,
    /// or iOS refuses the request, no other request is submitted.
    private var withdrawnSubmission: Int?
    private var handoffToken = 0
    /// The start the person asked for while a withdrawn request was settling.
    private var deferred: (submission: Int, limitMinutes: Int, guestName: String)?

    /// The unit tests give a job a scheduler, a clock and a timer of their own.
    init(
        scheduler: (any BackgroundJobScheduling)? = nil,
        configuration: Configuration,
        clock: (() -> TimeInterval)? = nil,
        later: Later? = nil
    ) {
        self.scheduler = scheduler ?? SystemBackgroundJobScheduler()
        self.configuration = configuration
        // The monotonic clock the time limit counts by, and the main queue.
        self.clock = clock ?? { MonotonicClock.continuousSeconds() }
        self.later = later ?? { seconds, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated { action() }
            }
        }
        pendingLimitMinutes = configuration.defaultLimitMinutes
    }

    var identifier: String { configuration.identifier }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var timeline: BackgroundJobTimeline? {
        if case let .running(timeline) = state { return timeline }
        return nil
    }

    /// Starts a job on the user's action. A guest needs no job while it is in
    /// front, so this only submits the request; the job runs from the moment
    /// iOS starts it.
    func start(limitMinutes: Int, guestName: String) {
        guard state == .idle else { return }
        pendingLimitMinutes = limitMinutes
        registerHandler()
        // iOS 27 submits off the calling thread and reports later, possibly
        // after it has already started the task, so the job counts as
        // submitted from here and a refusal puts it back.
        state = .submitted
        submissions += 1
        let submission = submissions
        // A request the job withdrew while it waited may still be launched,
        // and its launch is not this request's: this one waits for it to be
        // settled (`settleWithdrawn`).
        guard withdrawnSubmission == nil else {
            deferred = (submission, limitMinutes, guestName)
            print("\(configuration.logPrefix)background job waits for a withdrawn request")
            return
        }
        submit(submission, limitMinutes: limitMinutes, guestName: guestName)
    }

    private func submit(_ submission: Int, limitMinutes: Int, guestName: String) {
        scheduler.submit(
            identifier: identifier,
            title: configuration.words.title(guestName),
            subtitle: configuration.words.requested(limitMinutes)
        ) { [weak self] error in
            self?.refuse(submission, error: error)
        }
        print("\(configuration.logPrefix)background job submitted (\(limitMinutes) min)")
    }

    /// iOS refused the request. Only the submission that is still waiting
    /// is undone: the user may have stopped it, and started another, since.
    private func refuse(_ submission: Int, error: Error) {
        print("\(configuration.logPrefix)background job refused: \(error)")
        // A withdrawn request that iOS refused will never launch.
        if submission == withdrawnSubmission { settleWithdrawn() }
        guard state == .submitted, submission == submissions else { return }
        state = .idle
    }

    /// The user stopped the job, or the guest or its mode went away.
    func cancel() {
        guard state != .idle else { return }
        if state == .submitted { withdrawRequest() }
        finish(success: false, reason: "stopped")
    }

    /// The guest's run returned with `result`: it powered off, was stopped,
    /// failed to start or kept restarting. Whatever the job was keeping is
    /// gone, so the job ends now, as completed when the guest simply finished,
    /// and as failed when the run returned an error. A job that iOS has not
    /// started yet is withdrawn, and one it starts anyway is completed at once.
    func guestRunEnded(result: Int32) {
        guard state != .idle else { return }
        if state == .submitted { withdrawRequest() }
        finish(success: result == 0, reason: "guest ended")
    }

    /// Takes back the request that waits for iOS. A request that was never
    /// submitted (the start waited for an earlier one) has nothing to take
    /// back. One that was may still be launched, and is settled when its
    /// launch arrives, iOS refuses it, or the grace has passed.
    private func withdrawRequest() {
        if deferred != nil {
            deferred = nil
            return
        }
        scheduler.cancelRequest(identifier: identifier)
        withdrawnSubmission = submissions
        handoffToken += 1
        let token = handoffToken
        later(Self.handoffGrace) { [weak self] in
            guard let self, token == self.handoffToken else { return }
            self.settleWithdrawn()
        }
    }

    /// The withdrawn request's launch has come, or never will: the start that
    /// waited for it is submitted.
    private func settleWithdrawn() {
        withdrawnSubmission = nil
        handoffToken += 1
        guard let waiting = deferred, state == .submitted, waiting.submission == submissions else { return }
        deferred = nil
        submit(waiting.submission, limitMinutes: waiting.limitMinutes, guestName: waiting.guestName)
    }

    private func registerHandler() {
        guard !registered else { return }
        registered = scheduler.register(identifier: identifier) {
            [weak self] started in
            guard let self else {
                started.setTaskCompleted(success: false)
                return
            }
            self.begin(task: started)
        }
        print("\(configuration.logPrefix)background job handler registered=\(registered)")
    }

    private func begin(task: any BackgroundJobTask) {
        // The launch of a request the job withdrew, whatever has been asked
        // since: the request that was made after it is not yet submitted, or
        // is being submitted behind it.
        if withdrawnSubmission != nil {
            task.setTaskCompleted(success: false)
            settleWithdrawn()
            return
        }
        guard state == .submitted else {
            // The user stopped it, or the guest ended, before iOS started it.
            task.setTaskCompleted(success: false)
            return
        }
        let limitMinutes = pendingLimitMinutes
        let timeline = BackgroundJobTimeline(
            started: clock(),
            limit: TimeInterval(limitMinutes * 60)
        )
        self.task = task
        task.progress.totalUnitCount = timeline.totalUnits
        task.progress.completedUnitCount = 0
        // The expiration belongs to this task: one that arrives after the job
        // let go of it, and began another, ends nothing of the other.
        let owner = ObjectIdentifier(task)
        task.onExpiration { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let current = self.task, ObjectIdentifier(current) == owner else { return }
                    self.finish(success: false, reason: "expired")
                }
            }
        }
        lastSubtitleMinutes = Int.max
        state = .running(timeline)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        print("\(configuration.logPrefix)background job running for \(limitMinutes) min")
    }

    func tick() {
        guard case let .running(timeline) = state else { return }
        let now = clock()
        if timeline.isOver(at: now) {
            finish(success: true, reason: "time is up")
            return
        }
        task?.progress.completedUnitCount = timeline.completedUnits(at: now)
        let minutes = Int((timeline.remaining(at: now) / 60).rounded(.up))
        if minutes != lastSubtitleMinutes {
            lastSubtitleMinutes = minutes
            task?.updateTitle(
                task?.title ?? "",
                subtitle: timeline.subtitle(
                    at: now,
                    words: configuration.words
                )
            )
        }
    }

    private func finish(success: Bool, reason: String) {
        ticker?.invalidate()
        ticker = nil
        let finished = task
        task = nil
        state = .idle
        finished?.setTaskCompleted(success: success)
        print("\(configuration.logPrefix)background job ended (\(reason))")
        delegate?.jobDidEnd()
    }
}
