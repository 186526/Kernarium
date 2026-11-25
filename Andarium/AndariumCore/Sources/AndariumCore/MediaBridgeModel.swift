// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the host knows of the tool's session from the frames of one stream,
/// and when it lets the policy know. It has no clock of its own: every call is
/// given the time, so a test moves time by hand.
///
/// - The host applies at most four NOW a second and keeps the newest of those
///   that arrive faster: a frame carries the whole state, so a dropped one
///   leaves nothing wrong. A NOW older than the newest the host saw (the
///   serial counts from 0 and wraps at 2^32) is dropped.
/// - It holds the last picture it took until the stream ends. A NOW whose
///   artwork id is that picture's names it; any other id names no picture, and
///   the application's icon stands.
/// - A picture the host refused takes the held one away: the icon stands for
///   the 60 s that the decoder takes no picture.
public struct MediaBridgeModel: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// What `reading` returns has changed.
        case changed
        /// A NOW waits for its turn: ask `release` at this time (seconds on
        /// the stream's clock).
        case hold(until: Double)
    }

    /// What the stream has said of the session: nothing yet, or the session
    /// (nil: none qualifies).
    private enum Known: Sendable {
        case nothing
        case session(MediaSession?)
    }

    private var known = Known.nothing
    private var pending: MediaBridgeNow?
    private var lastAppliedAt = -Double.infinity
    private var newestSerial: UInt32?
    private var picture: MediaBridgeArtwork?
    /// The package of the session that is shown, for the commands that name it.
    public private(set) var shownPackage: String?

    public init() {}

    /// Whether the tool has said anything of the session yet.
    public var hasReading: Bool {
        if case .session = known { return true }
        return false
    }

    /// What the media policy reads: what the tool said, or that the host does
    /// not know yet (a stream that has said nothing, which leaves what the host
    /// knew as it was).
    public var reading: MediaReading {
        switch known {
        case .nothing: MediaReading(outcome: .unreadable)
        case .session(let session): MediaReading(outcome: .session(session))
        }
    }

    /// The picture the shown session names, or nil.
    public func artwork(id: UInt32) -> MediaBridgeArtwork? {
        guard id != 0, picture?.id == id else { return nil }
        return picture
    }

    /// Takes what a frame said at `now`.
    public mutating func receive(_ event: MediaBridgeEvent, at now: Double) -> Action {
        switch event {
        case .now(let frame):
            if let newest = newestSerial, Self.isOlder(frame.serial, than: newest) { return .none }
            newestSerial = frame.serial
            if now - lastAppliedAt >= MediaBridgeProtocol.nowApplyInterval {
                apply(frame, at: now)
                return .changed
            }
            pending = frame
            return .hold(until: lastAppliedAt + MediaBridgeProtocol.nowApplyInterval)
        case .artwork(let art):
            picture = art
            return .none
        case .artworkRefused:
            picture = nil
            return .none
        case .hello, .result, .skipped:
            return .none
        }
    }

    /// The time a held NOW was waiting for has come.
    public mutating func release(at now: Double) -> Action {
        guard let frame = pending else { return .none }
        let due = lastAppliedAt + MediaBridgeProtocol.nowApplyInterval
        guard now >= due else { return .hold(until: due) }
        apply(frame, at: now)
        return .changed
    }

    private mutating func apply(_ frame: MediaBridgeNow, at now: Double) {
        pending = nil
        lastAppliedAt = now
        guard let playing = frame.session else {
            known = .session(nil)
            shownPackage = nil
            return
        }
        let named = artwork(id: playing.artworkID) != nil ? playing.artworkID : nil
        shownPackage = playing.package
        known = .session(MediaSession(
            package: playing.package, state: playing.state, positionMs: playing.positionMs,
            speed: Double(playing.speed), updatedMs: 0, actions: MediaActions(rawValue: playing.actions),
            usage: playing.usage, playbackType: playing.playbackType, title: playing.title,
            artist: playing.artist, album: playing.album, durationMs: playing.durationMs, artworkID: named,
            source: .bridge))
    }

    /// Whether serial `a` is older than `b` on a counter that wraps at 2^32: it
    /// is behind by less than half the range.
    static func isOlder(_ a: UInt32, than b: UInt32) -> Bool {
        let behind = b &- a
        return behind != 0 && behind < 0x8000_0000
    }
}

/// When the host starts the tool again after a stream ended, as a pure value.
/// A tool that dies at once must not spin the host: each end that was not a
/// healthy run doubles the wait (1 s, 2 s, 4 s ... at most 60 s), a stream that
/// broke the protocol waits at least 10 s, and after eight in a row the host
/// stops asking until the run begins again (`reset`).
public struct MediaBridgeRestartPolicy: Equatable, Sendable {
    /// A stream that said HELLO and ran this long (seconds) was a healthy one,
    /// whatever ended it: a guest suspend ends every stream.
    public static let healthyAfter = 10.0
    public static let longestWait = 60.0
    public static let violationWait = 10.0
    public static let giveUpAfter = 8

    public private(set) var failures = 0
    /// The stream clock's time before which no stream starts.
    public private(set) var notBefore = 0.0

    public init() {}

    public var givenUp: Bool { failures >= Self.giveUpAfter }

    /// Whether a stream may start at `now`.
    public func mayStart(at now: Double) -> Bool { !givenUp && now >= notBefore }

    /// The seconds from `now` until the next start is allowed.
    public func wait(at now: Double) -> Double { max(notBefore - now, 0) }

    /// A stream ended at `now` after `ran` seconds from its HELLO (nil: no
    /// HELLO came). `violated` says it broke the protocol.
    public mutating func ended(at now: Double, ran: Double?, violated: Bool) {
        if let ran, ran >= Self.healthyAfter, !violated {
            failures = 0
            notBefore = now
            return
        }
        failures += 1
        var wait = min(pow(2, Double(failures - 1)), Self.longestWait)
        if violated { wait = max(wait, Self.violationWait) }
        notBefore = now + wait
    }

    /// A new run: nothing of the last carries over.
    public mutating func reset() { self = MediaBridgeRestartPolicy() }
}
