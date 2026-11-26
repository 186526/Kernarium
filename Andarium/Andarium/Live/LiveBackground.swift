// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Combine
import Foundation
import UIKit

extension BackgroundJob.Configuration {
    /// Andarium's continued task. Its identifier is under the application's own
    /// bundle identifier, which `BGTaskSchedulerPermittedIdentifiers` permits
    /// (`$(PRODUCT_BUNDLE_IDENTIFIER).guest.*`). The card's words are the
    /// application's own (`BackgroundWords`); the minutes of a task iOS has not
    /// started yet are all of its time.
    static var andarium: BackgroundJob.Configuration {
        BackgroundJob.Configuration(
            identifier: (Bundle.main.bundleIdentifier ?? "com.imxieyi.andarium") + ".guest.job",
            logPrefix: "Andarium: ",
            words: BackgroundJobWords(
                title: { _ in BackgroundWords.jobTitle },
                requested: { BackgroundWords.jobMinutesLeft($0) },
                minutesLeft: { BackgroundWords.jobMinutesLeft($0) },
                finishing: BackgroundWords.jobFinishing),
            defaultLimitMinutes: KeepRunningLimit.defaultMinutes)
    }
}

/// What keeps the guest running behind the edge for something of its own: the
/// Picture in Picture window of the mode of that name and the continued task of
/// Keep running. It tells the policy what they do (`PauseController`) and the
/// runtime what the policy asks of them; the policy decides what the guest does
/// meanwhile.
@MainActor
final class LiveBackground: BackgroundJobEnding, PictureInPictureEvents {
    /// The window's playback session does not mix with other audio, so that the
    /// application is the Now Playing app while it shows the window.
    let window = GuestPictureInPicture(
        configuration: GuestPictureInPicture.Configuration(logPrefix: "Andarium: ", mixesWithOthers: false))
    let job: BackgroundJob
    /// The policy told what the window and the task do.
    weak var pause: PauseController?
    /// Where the task stands changed: the Settings button follows it.
    var keepRunningChanged: @MainActor (KeepRunningState) -> Void = { _ in }
    private var jobState: AnyCancellable?

    /// The unit tests give the task a scheduler of their own.
    init(scheduler: (any BackgroundJobScheduling)? = nil) {
        job = BackgroundJob(scheduler: scheduler, configuration: .andarium)
        window.events = self
        job.delegate = self
        jobState = job.$state.sink { [weak self] state in
            MainActor.assumeIsolated { self?.keepRunningChanged(Self.keepRunning(state)) }
        }
    }

    static func keepRunning(_ state: BackgroundJob.State) -> KeepRunningState {
        switch state {
        case .idle: .idle
        case .submitted: .waiting
        case .running: .running
        }
    }

    /// What the system says of the window, read at an edge and where the
    /// application is active again.
    var windowState: BackgroundWindowState {
        if window.isActive { return .active }
        return window.canStart ? .possible : .none
    }

    // MARK: The run

    func guestStarted() {
        window.guestRunningChanged(true)
    }

    /// The run is over: a window and a task of it have nothing left to keep.
    /// The policy is told of the run's end by an input of its own, so the end of
    /// the task that follows from it is not news to it (and the guest finishing
    /// is the task's work done, not a guest the policy paused).
    func guestEnded(result: Int32) {
        window.guestRunningChanged(false)
        let policy = pause
        pause = nil
        job.guestRunEnded(result: result)
        pause = policy
    }

    /// The mode in force changed: the window is wanted, or not, from now on.
    func modeChanged() {
        window.refresh()
    }

    /// A guest paused for space is shown in no window and kept by no task.
    func spacePauseChanged(begun: Bool) {
        if begun { job.cancel() }
        window.refresh()
    }

    // MARK: Keep running

    func startKeepRunning(limitMinutes: Int) {
        job.start(limitMinutes: limitMinutes, guestName: "Android")
    }

    func stopKeepRunning() {
        job.cancel()
    }

    // MARK: What the window and the task tell the policy

    /// A window iOS shows after the policy paused the guest behind the edge
    /// (it did not show in time) is not taken, and the window closes.
    @discardableResult
    func pictureInPictureDidStart() -> Bool {
        pause?.windowDidStart()
        return pause?.phase != .paused
    }
    func pictureInPictureDidFailToStart() { pause?.windowDidFailToStart() }
    func pictureInPictureDidStop() { pause?.windowDidStop() }
    func jobDidEnd() { pause?.jobDidEnd() }

    /// What the policy did changed: a task whose guest the policy paused
    /// behind the edge keeps nothing, and iOS would go on showing it, and
    /// counting its time, for a guest that does not run.
    func policyChanged() {
        if pause?.phase == .paused { job.cancel() }
    }
}

extension LiveRuntime {
    /// Whether the guest of this run is to be shown in the window: it chose
    /// Picture in Picture, and the guest is running and not paused for space.
    var windowWanted: Bool {
        runActive && !pause.isPausedForSpace && effectiveBackgroundMode == .pictureInPicture
    }

    func startKeepRunning(limitMinutes: Int) {
        guard runActive, effectiveBackgroundMode == .keepRunning else { return }
        background.startKeepRunning(limitMinutes: limitMinutes)
    }

    func stopKeepRunning() {
        background.stopKeepRunning()
    }

    /// The person chose another mode while the guest runs (Settings has Home's
    /// row). The window is armed for Picture in Picture or let go of, the
    /// policy lets go of a keep the new mode does not name, and the Now Playing
    /// card follows the mode; the leave after reads the new one. The task of
    /// Keep running was ended by the model first, as Stop does.
    func backgroundModeChanged() {
        guard runActive else { return }
        background.modeChanged()
        pause.backgroundModeChanged()
        updateNowPlaying()
    }
}
