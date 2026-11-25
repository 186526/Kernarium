// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Reads Android's media for the policy and sends the commands iOS gave it,
/// through a `MediaSource`. It reads while Android's sound plays and not
/// otherwise (`MediaReadScheduler`), so a silent guest is never woken for it,
/// and it asks no guest that cannot be asked (`PauseController.guestCanBeAsked`).
///
/// What a source returns reaches the policy as `mediaSessionDidChange`, with
/// the guest run the read began in: a frame of an earlier run is dropped there.
@MainActor
final class MediaChannel {
    private let source: any MediaSource
    private let pause: PauseController
    private let timers: any PauseTimers
    private var scheduler = MediaReadScheduler()
    private var timer: (any PauseTimerHandle)?
    private var reads: Task<Void, Never>?
    /// Tells a read that ended from the one that replaced it.
    private var generation = 0
    /// The source's changes on their way to the actor.
    private let notices = MediaChangeNotices()

    init(source: any MediaSource, pause: PauseController, timers: any PauseTimers) {
        self.source = source
        self.pause = pause
        self.timers = timers
        // A source that is told of a change by the guest (the bridge's stream)
        // says so, from any thread, and the channel reads it again at once.
        // One notice waits for the actor at a time, however many changes come
        // meanwhile, and a notice of a run that ended meanwhile is void.
        let notices = notices
        source.observe { [weak self] in
            guard let run = notices.admit() else { return }
            Task { @MainActor [weak self] in
                guard notices.deliver(run) else { return }
                self?.sourceChanged()
            }
        }
    }

    isolated deinit {
        timer?.cancel()
        reads?.cancel()
        source.observe {}
        source.reset()
    }

    /// The source has something new to read.
    private func sourceChanged() {
        perform(scheduler.sourceChanged())
    }

    /// The output reported something (the policy was told too).
    func audio(_ event: AudioEvent) {
        perform(scheduler.audio(event))
    }

    /// Sends `op` to the session of `package`, which the host shows, and reads
    /// the session again once Android has settled.
    func send(_ op: AndroidMediaOp, to package: String) {
        let run = generation
        Task { [weak self, source] in
            let result = try? await source.send(op, to: package)
            guard let self, run == generation else { return }
            if result != nil { perform(scheduler.commandSent()) }
        }
    }

    /// A guest run began or ended: nothing of the last one carries over, and a
    /// stream the source holds ends.
    func reset() {
        generation += 1
        notices.invalidate()
        reads?.cancel()
        reads = nil
        perform(scheduler.reset())
        source.reset()
    }

    private func perform(_ action: MediaReadScheduler.Action) {
        switch action {
        case .none:
            break
        case .cancelTimer:
            timer?.cancel()
            timer = nil
        case .arm(let seconds):
            timer?.cancel()
            timer = timers.schedule(after: seconds) { [weak self] in
                guard let self else { return }
                timer = nil
                perform(scheduler.timerFired())
            }
        case .read:
            timer?.cancel()
            timer = nil
            read()
        }
    }

    private func read() {
        let run = generation
        reads = Task { [weak self, source] in
            guard let self else { return }
            var reading: MediaReading?
            let guestRun = pause.guestRun
            if pause.guestCanBeAsked {
                reading = try? await source.read()
            }
            guard run == generation, !Task.isCancelled else { return }
            if let reading, guestRun == pause.guestRun, case .session(let session) = reading.outcome {
                pause.mediaSessionDidChange(session, uptimeMs: reading.uptimeMs, guestRun: guestRun)
            }
            reads = nil
            perform(scheduler.readFinished())
        }
    }
}
