// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import GuestHostCore
import UIKit

/// What the policy reads of the run and of the person's choice. It is made
/// before the runtime it reads, which fills it in.
@MainActor
final class LiveMediaSettings {
    var mode: () -> BackgroundMode = { .pause }
    var run: () -> MediaRunConditions = { MediaRunConditions(booted: false) }
}

/// What the runtime keeps while Android's media is passed through: the one
/// guest run's reader, observers and card, which exist only for an image that
/// offers the passthrough.
@MainActor
final class LiveMedia {
    var effects: LiveMediaEffects?
    var audio: AudioActivityBridge?
    var session: AudioSessionObserver?
    var channel: MediaChannel?
    /// The card and the commands belong to the process: iOS keeps the handlers
    /// it was given, so one center serves every run.
    var nowPlaying: NowPlayingCenter?
    /// Writes a guest kept behind its screen back every minute.
    var syncTask: Task<Void, Never>?
    /// Looks at a paused card again, which expires by itself.
    var cardTimer: (any PauseTimerHandle)?
    var active = false
    /// How often a guest kept behind its screen is written back.
    static let syncInterval: Duration = .seconds(60)
}

extension LiveRuntime {
    /// The mode in force: the person's choice where it works on this image,
    /// Pause where it does not.
    var effectiveBackgroundMode: BackgroundMode {
        let offer = BackgroundModeOffer(mediaPassthrough: model?.mediaPassthroughOffered == true)
        return offer.effective(model?.guest?.background ?? .default)
    }

    /// What the run is doing, for the rule's first condition.
    var mediaRunConditions: MediaRunConditions {
        MediaRunConditions(
            normalRun: normalRun, booted: reachedBootCompleted, stopping: userStopped, pausedForSpace: false,
            shuttingDown: shuttingDown)
    }

    // MARK: A run

    /// A guest starts. On an image that passes media through, the output's
    /// events, iOS's interruptions and the media channel begin with it; on
    /// every other image nothing of this exists, and the guest pauses at the
    /// edge as it always has.
    func beginMedia() {
        guard let model, model.mediaPassthroughOffered, !media.active,
              let source = makeMediaSource(operations)
        else { return }
        media.active = true
        pauseEffects.owner.advance()
        let center = media.nowPlaying ?? NowPlayingCenter(
            sink: SystemNowPlayingInfo(), surface: SystemRemoteCommands(),
            apps: StoredMediaApps(store: { [weak model] in model?.androidApps.store }), timers: LivePauseTimers(),
            handler: { [weak self] command, card in self?.pause.remoteCommand(command, for: card) })
        center.refresh = { [weak self] in self?.updateNowPlaying() }
        media.nowPlaying = center
        let channel = MediaChannel(source: source, pause: pause, timers: LivePauseTimers())
        media.channel = channel
        media.effects?.dispatch = { [weak channel] op, package in channel?.send(op, to: package) }
        let heard: @MainActor (AudioEvent) -> Void = { [weak self] event in
            self?.pause.audioEvent(event)
            self?.media.channel?.audio(event)
        }
        let audio = AudioActivityBridge(tell: heard)
        media.audio = audio
        audio.install()
        let session = AudioSessionObserver { [weak self] event in self?.pause.audioEvent(event) }
        media.session = session
        session.start()
    }

    /// The run ended: what it showed goes, and what it held.
    func endMedia() {
        guard media.active else { return }
        media.active = false
        // Work still waiting on the runtime's queue was asked for this run.
        pauseEffects.owner.advance()
        media.audio?.uninstall()
        media.audio = nil
        media.session?.stop()
        media.session = nil
        media.channel?.reset()
        media.channel = nil
        media.effects?.dispatch = { _, _ in }
        media.nowPlaying?.clear()
        media.syncTask?.cancel()
        media.syncTask = nil
        media.cardTimer?.cancel()
        media.cardTimer = nil
    }

    /// The guest restarted itself and its new kernel is up: nothing of what the
    /// host knew of the old one's media holds.
    func guestRestartedMedia() {
        guard media.active else { return }
        pauseEffects.owner.advance()
        pause.guestDidRestart()
        media.channel?.reset()
        media.audio?.reset()
        media.audio?.sync()
    }

    // MARK: What the host shows

    /// What the host knows of the media, or the phase, changed: the card and
    /// the commands follow, and so does the minute's write-back.
    func mediaChanged() {
        updateNowPlaying()
        updateMediaSync()
        updateSpaceWatch()
    }

    /// Shows the card the plan decides, and looks at it again when it ages: a
    /// paused card goes ten minutes after the media last played.
    func updateNowPlaying() {
        guard media.active, let center = media.nowPlaying else { return }
        let now = MonotonicClock.continuousSeconds()
        let state = pause.mediaState
        let plan = NowPlayingPlan.make(
            state: state, mode: effectiveBackgroundMode, now: now, appLabel: center.appLabel(for: state.session?.package))
        center.show(plan, now: now, run: pause.guestRun)
        media.cardTimer?.cancel()
        media.cardTimer = nil
        // The card looks again when it may change with no input: a stream that
        // stopped says playing for its sound window, and a paused card ages out.
        if let delay = NowPlayingPlan.look(after: plan, state: state, now: now) {
            media.cardTimer = LivePauseTimers().schedule(after: delay) { [weak self] in
                self?.media.cardTimer = nil
                self?.updateNowPlaying()
            }
        }
    }

    /// While the guest is kept running behind its screen, its storage is
    /// written back every minute: iOS may end the application without a word,
    /// and a write-back at the edge alone would be all that is on disk.
    private func updateMediaSync() {
        guard pause.phase == .media else {
            media.syncTask?.cancel()
            media.syncTask = nil
            return
        }
        guard media.syncTask == nil else { return }
        let run = pauseEffects.owner.current
        media.syncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: LiveMedia.syncInterval)
                // A run that ended takes its minute with it.
                guard !Task.isCancelled, let self, pauseEffects.owner.owns(run) else { return }
                guard pause.phase == .media else { continue }
                pauseEffects.syncGuest(reason: "media")
            }
        }
    }

    /// iOS is short of memory: a guest kept behind its screen has what it
    /// wrote on disk before iOS ends the application.
    func memoryWarning() {
        guard pause.phase == .media else { return }
        pauseEffects.syncGuest(reason: "memory warning")
    }
}
