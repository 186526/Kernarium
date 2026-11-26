// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What Kernarium decides about its job: the task identifier its `Info.plist`
/// permits, and the words of the task card, which Kernarium shows in English.
extension BackgroundJob.Configuration {
    static let kernarium = BackgroundJob.Configuration(
        identifier: "com.imxieyi.Kernarium.guest.job",
        logPrefix: "Kernarium: ",
        words: BackgroundJobWords(
            title: { "\($0) is running" },
            requested: {
                "Stops after " + BackgroundSettings.limitTitle(minutes: $0)
            },
            minutesLeft: { $0 == 1 ? "1 minute left" : "\($0) minutes left" },
            finishing: "Finishing"
        ),
        defaultLimitMinutes: BackgroundSettings.defaultLimitMinutes
    )
}

extension BackgroundJob {
    static let identifier = Configuration.kernarium.identifier
    static let shared = BackgroundJob()

    /// The unit tests give a job a scheduler, a clock and a timer of their own.
    convenience init(
        scheduler: (any BackgroundJobScheduling)? = nil,
        clock: (() -> TimeInterval)? = nil,
        later: Later? = nil
    ) {
        self.init(scheduler: scheduler, configuration: .kernarium, clock: clock, later: later)
    }

    /// The policy told when the job ends.
    var controller: BackgroundController? {
        get { delegate as? BackgroundController }
        set { delegate = newValue }
    }

    /// Whether an automation launch starts the job with its guest: it asked
    /// to, the guest chose the keep-running mode, and no job exists yet.
    static func startsWithGuest(
        asked: Bool,
        mode: BackgroundMode,
        state: State
    ) -> Bool {
        asked && mode == .keepRunning && state == .idle
    }

    /// The guest's settings may have changed: a job belongs to the keep-running
    /// mode, so leaving the mode ends it.
    func reconcile(mode: BackgroundMode) {
        if mode != .keepRunning { cancel() }
    }
}

extension BackgroundJobTimeline {
    /// What the system's progress card says about the time left.
    func subtitle(at now: TimeInterval) -> String {
        subtitle(at: now, words: BackgroundJob.Configuration.kernarium.words)
    }
}
