// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import MediaPlayer
import UIKit

/// iOS's Now Playing information, as `NowPlayingCenter` gives it. The system's
/// is `MPNowPlayingInfoCenter`; a test gives its own.
@MainActor
protocol NowPlayingInfoSink: AnyObject {
    var info: [String: Any]? { get set }
    var state: MPNowPlayingPlaybackState { get set }
}

/// iOS's remote commands (the Lock Screen, Control Center, AirPods, CarPlay):
/// which are drawn, and where they go. The system's is `MPRemoteCommandCenter`.
@MainActor
protocol RemoteCommandSurface: AnyObject {
    /// Turns exactly these commands on and every other one off, so that iOS
    /// draws no control that does nothing.
    func enable(_ commands: RemoteCommands)
    /// Where a command goes, with the card that was shown when iOS handed the
    /// command over (`showsCard`). It is called once, before the first card.
    func deliver(to handler: @escaping @MainActor (RemoteCommand, RemoteCardBinding?) -> Void)
    /// The card the commands are for now, or nil for none: read when a command
    /// arrives, on whatever thread the system delivers it, so that a command
    /// that waits in a queue is still for the card it was given for.
    func showsCard(_ card: RemoteCardBinding?)
}

/// What the Now Playing card shows of an Android app: the label that stands for
/// an empty title and the icon that stands for missing album art, both from the
/// host's own cache of Android's apps.
@MainActor
protocol MediaAppLookup: AnyObject {
    func label(forPackage package: String) -> String?
    func icon(forPackage package: String) -> UIImage?
}

/// The Now Playing card and the remote commands for Android's media. It shows
/// what `NowPlayingPlan` decided from the host's cached state, and hands what
/// iOS asks for (Play, Pause, Next and the rest) to `deliver`, which answers
/// the system at once: the work runs later, because a guest that paused in the
/// background has to be woken first.
///
/// Nothing in it reads the guest. A title, an artist and an album reached the
/// plan through the sanitiser (`MediaText`) and the artwork is the album art
/// the media bridge sent or the Android app's icon from the host's own cache,
/// never a picture the host decoded from the guest's bytes.
@MainActor
final class NowPlayingCenter {
    private let sink: any NowPlayingInfoSink
    private let surface: any RemoteCommandSurface
    private let apps: any MediaAppLookup
    /// The least time between two writes to iOS's Now Playing display: a guest
    /// that changes its media at will gets no more writes than this allows, and
    /// the last state it left is the one that is shown.
    static let minimumInterval = 1.0

    private var publication = NowPlayingPublication()
    private var shown: NowPlayingPlan?
    private var icon: (package: String, image: UIImage?)?
    private let timers: any PauseTimers
    private var lastWrite: Double?
    private var deferred: (any PauseTimerHandle)?
    /// Asks the owner to decide the plan again: called when a change that waited
    /// for the interval is due, and the owner's `show` publishes what is true
    /// then.
    var refresh: (@MainActor () -> Void)?

    /// `handler` receives the command iOS gave and the card it was given for,
    /// on the main actor.
    init(
        sink: any NowPlayingInfoSink, surface: any RemoteCommandSurface, apps: any MediaAppLookup,
        timers: any PauseTimers,
        handler: @escaping @MainActor (RemoteCommand, RemoteCardBinding?) -> Void
    ) {
        self.sink = sink
        self.surface = surface
        self.apps = apps
        self.timers = timers
        surface.enable([])
        surface.deliver(to: handler)
    }

    /// The label of the Android app that owns the media, for a title that is
    /// empty.
    func appLabel(for package: String?) -> String? {
        package.flatMap { apps.label(forPackage: $0) }
    }

    /// Shows `plan`, or no card for nil, when it differs from what is shown.
    /// `run` is the guest run the plan is of: the commands iOS hands over while
    /// the card stands are for this session of this run.
    func show(_ plan: NowPlayingPlan?, now: Double, run: Int) {
        defer { surface.showsCard(shown.map { RemoteCardBinding(package: $0.package, run: run) }) }
        // A change that comes inside the interval waits for its end and is
        // decided again then: every state in between is skipped, and the last
        // one is shown.
        if let lastWrite, now - lastWrite < Self.minimumInterval, publication.wouldPublish(plan, now: now) {
            deferred?.cancel()
            deferred = timers.schedule(after: Self.minimumInterval - max(now - lastWrite, 0) + 0.01) { [weak self] in
                self?.deferred = nil
                self?.refresh?()
            }
            return
        }
        guard publication.shouldPublish(plan, now: now) else { return }
        deferred?.cancel()
        deferred = nil
        lastWrite = now
        shown = plan
        guard let plan else {
            surface.enable([])
            sink.info = nil
            sink.state = .stopped
            return
        }
        surface.enable(plan.commands)
        sink.info = Self.info(for: plan, artwork: artwork(for: plan))
        sink.state = plan.playback == .playing ? .playing : .paused
    }

    /// Takes the card away, and asks no more commands of iOS.
    func clear() {
        publication.reset()
        deferred?.cancel()
        deferred = nil
        lastWrite = nil
        shown = nil
        surface.showsCard(nil)
        surface.enable([])
        sink.info = nil
        sink.state = .stopped
    }

    /// What is shown now.
    var current: NowPlayingPlan? { shown }

    // MARK: Building the card

    /// The values iOS reads, from MediaPlayer's own keys.
    static func info(for plan: NowPlayingPlan, artwork: UIImage?) -> [String: Any] {
        var info: [String: Any] = [:]
        if let title = plan.title { info[MPMediaItemPropertyTitle] = title }
        if let artist = plan.artist { info[MPMediaItemPropertyArtist] = artist }
        if let album = plan.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let duration = plan.durationSeconds { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let elapsed = plan.elapsedSeconds { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        info[MPNowPlayingInfoPropertyPlaybackRate] = plan.rate
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = plan.isLiveStream
        // No picture leaves the guest in the background, and what plays is
        // sound: iOS draws the audio card.
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
        if let artwork {
            // The request handler runs on a queue of the system's own.
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        return info
    }

    /// The artwork of the card: the icon of the Android app that plays. None
    /// where the host has no icon for it, and iOS then draws Andarium's own.
    private func artwork(for plan: NowPlayingPlan) -> UIImage? {
        switch plan.artwork {
        case .albumArt:
            // Album art arrives with the media bridge's client, which gives
            // the plan its pictures; the app's icon stands in meanwhile.
            return appIcon(plan.package)
        case .appIcon(let package):
            return appIcon(package)
        }
    }

    private func appIcon(_ package: String) -> UIImage? {
        if let icon, icon.package == package { return icon.image }
        let image = apps.icon(forPackage: package)
        icon = (package, image)
        return image
    }
}

/// `MPNowPlayingInfoCenter`.
@MainActor
final class SystemNowPlayingInfo: NowPlayingInfoSink {
    var info: [String: Any]? {
        get { MPNowPlayingInfoCenter.default().nowPlayingInfo }
        set { MPNowPlayingInfoCenter.default().nowPlayingInfo = newValue }
    }

    var state: MPNowPlayingPlaybackState {
        get { MPNowPlayingInfoCenter.default().playbackState }
        set { MPNowPlayingInfoCenter.default().playbackState = newValue }
    }

    init() {}
}

/// `MPRemoteCommandCenter`. Every handler answers the system at once and hands
/// the command to the main actor.
@MainActor
final class SystemRemoteCommands: RemoteCommandSurface {
    /// The card the commands are for. The system delivers a command on a queue
    /// of its own and the main queue takes it later: the card is read when the
    /// system delivers, so that what changes meanwhile does not change whom the
    /// command was for.
    private final class CardBox: @unchecked Sendable {
        private let lock = NSLock()
        private var card: RemoteCardBinding?
        var value: RemoteCardBinding? {
            get { lock.withLock { card } }
            set { lock.withLock { card = newValue } }
        }
    }

    private var handler: (@MainActor (RemoteCommand, RemoteCardBinding?) -> Void)?
    private let box = CardBox()

    init() {}

    func showsCard(_ card: RemoteCardBinding?) {
        box.value = card
    }

    func enable(_ commands: RemoteCommands) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = commands.contains(.play)
        center.pauseCommand.isEnabled = commands.contains(.pause)
        center.togglePlayPauseCommand.isEnabled = commands.contains(.togglePlayPause)
        center.nextTrackCommand.isEnabled = commands.contains(.nextTrack)
        center.previousTrackCommand.isEnabled = commands.contains(.previousTrack)
        center.skipForwardCommand.isEnabled = commands.contains(.skipForward)
        center.skipBackwardCommand.isEnabled = commands.contains(.skipBackward)
        center.changePlaybackPositionCommand.isEnabled = commands.contains(.changePlaybackPosition)
        center.stopCommand.isEnabled = commands.contains(.stop)
    }

    func deliver(to handler: @escaping @MainActor (RemoteCommand, RemoteCardBinding?) -> Void) {
        guard self.handler == nil else {
            self.handler = handler
            return
        }
        self.handler = handler
        let center = MPRemoteCommandCenter.shared()
        let interval = [NSNumber(value: NowPlayingPlan.skipInterval)]
        center.skipForwardCommand.preferredIntervals = interval
        center.skipBackwardCommand.preferredIntervals = interval
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .togglePlayPause }
        add(center.nextTrackCommand) { _ in .nextTrack }
        add(center.previousTrackCommand) { _ in .previousTrack }
        add(center.stopCommand) { _ in .stop }
        add(center.skipForwardCommand) { event in
            .skipForward(seconds: (event as? MPSkipIntervalCommandEvent)?.interval ?? NowPlayingPlan.skipInterval)
        }
        add(center.skipBackwardCommand) { event in
            .skipBackward(seconds: (event as? MPSkipIntervalCommandEvent)?.interval ?? NowPlayingPlan.skipInterval)
        }
        let box = box
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            let card = box.value
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handler?(.changePlaybackPosition(seconds: position), card) }
            }
            return .success
        }
    }

    private func add(_ command: MPRemoteCommand, _ make: @escaping @Sendable (MPRemoteCommandEvent) -> RemoteCommand) {
        let box = box
        command.addTarget { [weak self] event in
            let remote = make(event)
            let card = box.value
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handler?(remote, card) } }
            return .success
        }
    }
}

/// The host's own cache of Android's apps, by package.
@MainActor
final class StoredMediaApps: MediaAppLookup {
    private let store: () -> AndroidAppStore?

    init(store: @escaping () -> AndroidAppStore?) {
        self.store = store
    }

    func label(forPackage package: String) -> String? {
        store()?.catalog()?.app(forPackage: package)?.label
    }

    func icon(forPackage package: String) -> UIImage? {
        guard let store = store(), let app = store.catalog()?.app(forPackage: package),
              let data = store.icon(of: app)
        else { return nil }
        return UIImage(data: data)
    }
}
