// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Android's `PlaybackState` codes (`android.media.session.PlaybackState`).
public enum AndroidPlayback {
    public static let none = 0
    public static let stopped = 1
    public static let paused = 2
    public static let playing = 3
    public static let fastForwarding = 4
    public static let rewinding = 5
    public static let buffering = 6
    public static let error = 7
    public static let connecting = 8
    public static let skippingToPrevious = 9
    public static let skippingToNext = 10
    public static let skippingToQueueItem = 11

    /// The states that count as playing: PLAYING, FAST_FORWARDING,
    /// REWINDING, BUFFERING, CONNECTING and the three SKIPPING_TO_*. A code
    /// outside Android's own range is no state.
    public static func isPlaying(_ state: Int) -> Bool {
        switch state {
        case playing, fastForwarding, rewinding, buffering, connecting,
             skippingToPrevious, skippingToNext, skippingToQueueItem:
            true
        default:
            false
        }
    }

    /// The states in which the player waits for something and may be silent
    /// for longer without having stopped.
    public static func isWaiting(_ state: Int) -> Bool {
        state == buffering || state == connecting
    }
}

/// The bits of Android's `PlaybackState.getActions()` the host maps
/// (`PlaybackState.ACTION_*`). Bits it does not name are carried and ignored.
public struct MediaActions: OptionSet, Equatable, Sendable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let stop = MediaActions(rawValue: 1 << 0)
    public static let pause = MediaActions(rawValue: 1 << 1)
    public static let play = MediaActions(rawValue: 1 << 2)
    public static let rewind = MediaActions(rawValue: 1 << 3)
    public static let skipToPrevious = MediaActions(rawValue: 1 << 4)
    public static let skipToNext = MediaActions(rawValue: 1 << 5)
    public static let fastForward = MediaActions(rawValue: 1 << 6)
    public static let seekTo = MediaActions(rawValue: 1 << 8)
    public static let playPause = MediaActions(rawValue: 1 << 9)
}

/// The media session Android's own media key routing would reach, as the host
/// last read it. Every field came from the guest and is untrusted: the dump
/// parser (`MediaSessionDump`) and the bridge's decoder bound each one before
/// they build this, and the text goes through `MediaText` before anything
/// shows it.
public struct MediaSession: Equatable, Sendable {
    /// Where the host read the session: the dump of `dumpsys media_session`,
    /// which gives no duration, no artwork and no seeking, or the media bridge
    /// tool.
    public enum Source: Equatable, Sendable {
        case dump, bridge
    }

    /// `AudioAttributes` usage the session's playback declares:
    /// USAGE_UNKNOWN (0) and USAGE_MEDIA (1) count as media.
    public static let mediaUsages: Set<Int> = [0, 1]
    /// `PlaybackInfo.PLAYBACK_TYPE_LOCAL`; remote (2) is casting.
    public static let localPlayback = 1
    /// The longest an Android package name is (`PackageManager`).
    public static let packageLimit = 255
    /// The longest title, artist or album the host keeps, in UTF-8 bytes: the
    /// bridge's string bound.
    public static let textLimit = 1024

    /// The owning application, validated by `isPackageName`: it names the
    /// session in a command and finds its icon in the host's own cache by
    /// exact match, and is used for nothing else.
    public var package: String
    public var state: Int
    /// The position in milliseconds when `updatedMs` was read, or -1 when the
    /// session does not know it.
    public var positionMs: Int64
    public var speed: Double
    /// Android's elapsed real time in milliseconds when the state was last
    /// updated, or 0 when the host could not read it.
    public var updatedMs: Int64
    public var actions: MediaActions
    public var usage: Int
    public var playbackType: Int
    public var title: String
    public var artist: String
    public var album: String
    /// The track's length in milliseconds, or -1 when the source does not
    /// know it (a dump never does).
    public var durationMs: Int64
    /// The bridge's id for the album art it sent, nil when there is none.
    public var artworkID: UInt32?
    public var source: Source

    public init(
        package: String, state: Int, positionMs: Int64 = -1, speed: Double = 1, updatedMs: Int64 = 0,
        actions: MediaActions = [], usage: Int = 1, playbackType: Int = MediaSession.localPlayback,
        title: String = "", artist: String = "", album: String = "", durationMs: Int64 = -1,
        artworkID: UInt32? = nil, source: Source = .dump
    ) {
        self.package = package
        self.state = state
        self.positionMs = positionMs
        self.speed = speed
        self.updatedMs = updatedMs
        self.actions = actions
        self.usage = usage
        self.playbackType = playbackType
        self.title = title
        self.artist = artist
        self.album = album
        self.durationMs = durationMs
        self.artworkID = artworkID
        self.source = source
    }

    public var isPlaying: Bool { AndroidPlayback.isPlaying(state) }

    /// Whether the host can ask this session to seek: only the bridge can.
    public var canSeek: Bool { source == .bridge }

    /// Whether `text` is a package name the host will use: dot-separated
    /// segments of ASCII letters, digits and underscores, each starting with
    /// a letter or underscore, at most `packageLimit` bytes in all.
    public static func isPackageName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= packageLimit else { return false }
        var segmentStart = true
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "."):
                if segmentStart { return false }
                segmentStart = true
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "_"):
                segmentStart = false
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                if segmentStart { return false }
            default:
                return false
            }
        }
        return !segmentStart
    }

    /// The position in seconds at `uptimeMs` of Android's elapsed real time,
    /// carried forward at the session's speed while it plays; nil when the
    /// session does not know its position. Never negative, never past a
    /// known duration. The carry is bounded to a day, so a stale or forged
    /// update time cannot throw the figure far.
    public func elapsedSeconds(atUptimeMs uptimeMs: Int64?) -> Double? {
        guard positionMs >= 0 else { return nil }
        var position = Double(positionMs)
        if isPlaying, let uptimeMs, updatedMs > 0, uptimeMs > updatedMs {
            let carried = min(Double(uptimeMs - updatedMs), Self.carryLimitMs)
            position += carried * playbackRate
        }
        if durationMs > 0 { position = min(position, Double(durationMs)) }
        return max(position, 0) / 1000
    }

    /// What iOS extrapolates the position by: the speed while the state is
    /// playing, else 0. A session that waits (buffering, connecting) stands
    /// still, and Media3 reports speed 0 there; a session that plays and
    /// reports no speed plays at 1.
    public var playbackRate: Double {
        guard isPlaying, !AndroidPlayback.isWaiting(state) else { return 0 }
        guard speed.isFinite, speed > 0 else { return 1 }
        return min(speed, Self.speedLimit)
    }

    static let carryLimitMs = 24.0 * 3600 * 1000
    /// The fastest rate the host passes on.
    static let speedLimit = 16.0
}

/// What the host's audio output reports (`set_audio_activity_callback` of the
/// runtime), as it reaches the policy.
public enum AudioEvent: Equatable, Sendable {
    /// The guest's playback stream started (PCM start).
    case outputStarted
    /// The stream stopped, and may start again.
    case outputStopped
    /// The stream was released: Android's output went to standby.
    case outputReleased
    /// The stream has run for 60 s of digital silence.
    case silence
    /// Another app, a call or Siri took the audio session.
    case interruptionBegan
    /// The interruption ended; `shouldResume` is iOS's own advice.
    case interruptionEnded(shouldResume: Bool)
    /// The route's old device went away (headphones unplugged, Bluetooth
    /// lost).
    case routeLost
}

/// Whether the guest's sound reaches the host's output: a stream running, or
/// one that ran within `window`, and not one that has been digitally silent.
public struct AudioOutput: Equatable, Sendable {
    /// How recently the stream must have run: Android's output standby
    /// releases the device about this long after the last sound.
    public static let window = 3.0

    public private(set) var running = false
    public private(set) var stoppedAt: Double?
    public private(set) var silent = false

    public init() {}

    /// Applies an output event at `now` (seconds on a monotonic clock).
    /// Interruption and route events say nothing about the stream.
    public mutating func apply(_ event: AudioEvent, at now: Double) {
        switch event {
        case .outputStarted:
            running = true
            stoppedAt = nil
            silent = false
        case .outputStopped:
            guard running else { return }
            running = false
            stoppedAt = now
        case .outputReleased:
            running = false
            stoppedAt = nil
            silent = false
        case .silence:
            if running { silent = true }
        case .interruptionBegan, .interruptionEnded, .routeLost:
            break
        }
    }

    /// Whether sound reaches the output at `now`.
    public func isSounding(at now: Double) -> Bool {
        guard !silent else { return false }
        if running { return true }
        guard let stoppedAt else { return false }
        return max(now - stoppedAt, 0) <= Self.window
    }

    /// When the sound window of a stopped stream ends, so that a policy can
    /// look again then; nil when nothing is waiting on it.
    public var windowEnd: Double? { running ? nil : stoppedAt.map { $0 + Self.window } }
}

/// What the host knows of Android's media: the chosen session as last read,
/// and the output's state. A value that the policy and the Now Playing plan
/// both read, with every time on one monotonic clock the caller supplies.
public struct MediaState: Equatable, Sendable {
    /// How long a paused session keeps its card after it last played.
    public static let cardRetention = 10.0 * 60

    public private(set) var session: MediaSession?
    public private(set) var output = AudioOutput()
    private var lastPlayed: Played?

    private struct Played: Equatable, Sendable {
        var package: String
        var at: Double
    }

    public init() {}

    /// The session the host reads now, or nil when there is none.
    public mutating func update(session: MediaSession?, at now: Double) {
        self.session = session
        guard let session else {
            lastPlayed = nil
            return
        }
        if MediaRule.refusal(of: session) == nil { lastPlayed = Played(package: session.package, at: now) }
    }

    public mutating func apply(_ event: AudioEvent, at now: Double) {
        output.apply(event, at: now)
    }

    /// Nothing is known: the run ended.
    public mutating func reset() {
        self = MediaState()
    }

    /// Whether a session that is not playing still has its card: it played
    /// within `cardRetention` of `now`, and the session is still the app that
    /// played.
    public func cardIsKept(at now: Double) -> Bool {
        guard let session, let lastPlayed, lastPlayed.package == session.package else { return false }
        return max(now - lastPlayed.at, 0) <= Self.cardRetention
    }
}
