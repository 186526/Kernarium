// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The device's position source as a session drives it: the application reads
/// iOS's Core Location while it runs, and hands each reading to the session's
/// `deliver`.
@MainActor
public protocol LocationUpdates: AnyObject {
    /// Starts reading positions; a reading already running stays.
    func start()
    /// Stops reading.
    func stop()
    /// The position the system last read, if it has one, however old: the
    /// receiver decides whether it is still worth reporting.
    func lastKnown() -> LocationFix?
}

extension LocationUpdates {
    public func lastKnown() -> LocationFix? { nil }
}

/// Why the system cannot read positions, as the session needs it.
public enum LocationFailure: Equatable, Sendable {
    /// The system refused: the access is not there. Reading ends until the
    /// access changes.
    case denied
    /// The system cannot place the device now (no signal, no network) and
    /// keeps trying. Reading goes on.
    case unavailable
}

/// The guest's GNSS receiver, where the session's fixes go.
@MainActor
public protocol LocationSink: AnyObject {
    /// The newest position. The receiver repeats it for as long as it stays
    /// worth reporting.
    func report(_ fix: LocationFix)
    /// Drops the position the receiver holds: it reports no fix until the
    /// next one.
    func clear()
}

/// Shares the device's location with the guest's GNSS receiver while all of
/// these hold, and reads it from iOS only then:
///
/// - the person's Location switch is on;
/// - iOS allows Andarium to use the location while it is in use;
/// - Andarium is in front, and the guest is not held still;
/// - a normal run of the guest is going; and
/// - the guest has powered its receiver (an Android app wants a position).
///
/// The receiver's power events are a level: one repeats, and one can arrive
/// late at a guest's end, so a run's end or a restart is what forgets the
/// power, and an event outside a run is ignored. When any condition ends the
/// reading stops and the held position is dropped at once.
///
/// A position goes to the guest only if it was read under the accuracy iOS
/// grants now: a change of the authorization drops what the receiver holds
/// first, and a position still on its way from before the change (tagged the
/// other class) is dropped, so a position of the old class is never repeated
/// under the new one.
///
/// A device that stands still gets no new position for long stretches, so
/// the session hands the system's last known position to the receiver when
/// reading starts, and the receiver holds the newest one while the session
/// stays live (see the GNSS device's README). Whatever withdraws the
/// position (the person's switch going off, the access changing or going, a
/// refusal, the run ending) also ends the claim of every position measured
/// until then: the system may still hold one, and it is neither seeded nor
/// delivered again; only a position measured afterwards is. A pause that
/// withdraws nothing of the person's (Andarium leaving the front, the guest
/// stopping its receiver) keeps the claim. A refusal the system reports
/// ends the reading until the access changes. A device the system cannot
/// place right now keeps the position the receiver holds. A failure shows in
/// `failure` until a position is accepted or a reading starts or ends.
///
/// The session runs on the main actor, where Core Location delivers.
@MainActor
public final class LocationSession {
    private let updates: any LocationUpdates
    private let sink: any LocationSink

    private var switchOn = false
    private var authorization = LocationAuthorization.notDetermined
    private var foreground = false
    private var running = false
    private var receiverPowered = false
    private var locating = false
    private var deniedUnder: LocationAuthorization?
    private let now: @MainActor () -> Date
    /// Until when the positions measured are no longer the guest's to have
    /// (UTC nanoseconds): the last time the person's claim on them ended.
    private var revokedAt: Int64?

    /// A reduced position is never finer than this many meters. A last known
    /// position that claims to be finer, tagged approximate, is an older
    /// precise one and is never handed to the guest as the person's
    /// approximate location.
    public static let reducedAccuracyFloor = 1_000.0

    /// `now` is the clock the withdrawals are dated by; the positions' own
    /// times come from the same system clock.
    public init(updates: any LocationUpdates, sink: any LocationSink, now: @escaping @MainActor () -> Date = { Date() }) {
        self.updates = updates
        self.sink = sink
        self.now = now
    }

    /// Whether positions are being read for the guest now.
    public var isLocating: Bool { locating }

    /// What the system last said it could not do, until a position is
    /// accepted or a reading starts or ends.
    public private(set) var failure: LocationFailure?

    /// What is wanted now: `enabled` is the person's switch as the screens
    /// show it, `authorization` what iOS says, `foreground` that Andarium is
    /// active and not holding the guest still, and `running` that a normal
    /// run of the guest has begun and not ended. The end of a run forgets the
    /// receiver's power.
    public func update(enabled: Bool, authorization: LocationAuthorization, foreground: Bool, running: Bool) {
        let changed = authorization != self.authorization
        if changed { deniedUnder = nil }
        // The person's claim on what was read ends with the switch, with the
        // access (the first answer is not a change of it: nothing could have
        // been read before), and with the run.
        let changedAccess = changed && self.authorization != .notDetermined
        if changedAccess || (switchOn && !enabled) || (self.running && !running) { revoke() }
        self.switchOn = enabled
        self.authorization = authorization
        self.foreground = foreground
        if !running { receiverPowered = false }
        self.running = running
        reconcile(authorizationChanged: changed)
    }

    /// The guest powered its receiver (true) or stopped it (false). Outside a
    /// run the event is a late one and means nothing.
    public func receiverPower(_ powered: Bool) {
        guard running else { return }
        receiverPowered = powered
        reconcile(authorizationChanged: false)
    }

    /// The guest restarted itself: the new boot powers its receiver again if
    /// an application wants it.
    public func guestRestarted() {
        receiverPowered = false
        reconcile(authorizationChanged: false)
    }

    /// A position iOS read, which is the receiver's only while all the
    /// conditions hold and its class is the one iOS grants now.
    public func deliver(_ fix: LocationFix) {
        guard locating, fix.approximate == authorization.isApproximate, !predatesRevocation(fix) else { return }
        failure = nil
        sink.report(fix)
    }

    /// iOS could not read a position. Outside a reading it means nothing.
    /// A refusal drops the receiver's position and ends the reading, which
    /// starts again when the access changes. "Cannot place the device now"
    /// is what iOS says when it has nothing new, as a device that stands
    /// still does: the receiver keeps the position it holds (its own bound
    /// and the widening of its accuracy apply), the reading goes on, and
    /// the failure shows in `failure` until the next position.
    public func failed(_ failure: LocationFailure) {
        guard locating, self.failure != failure else { return }
        self.failure = failure
        guard failure == .denied else { return }
        revoke()
        sink.clear()
        deniedUnder = authorization
        locating = false
        updates.stop()
    }

    private var wanted: Bool {
        switchOn && authorization.allowsLocating && foreground && running && receiverPowered
            && deniedUnder == nil
    }

    private func revoke() {
        let seconds = now().timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) < 9e9 else { return }
        revokedAt = Int64((seconds * 1e9).rounded())
    }

    /// Whether `fix` was measured before the person's claim last ended.
    private func predatesRevocation(_ fix: LocationFix) -> Bool {
        guard let revokedAt else { return false }
        return fix.utcNanoseconds <= revokedAt
    }

    /// The last known position, when the guest may have it as the position
    /// of the class iOS grants now.
    private func seed() -> LocationFix? {
        guard let fix = updates.lastKnown(), fix.approximate == authorization.isApproximate,
            !predatesRevocation(fix)
        else { return nil }
        if fix.approximate, (fix.horizontalAccuracy ?? 0) < Self.reducedAccuracyFloor { return nil }
        return fix
    }

    private func reconcile(authorizationChanged: Bool) {
        if authorizationChanged { sink.clear() }
        let want = wanted
        if want, !locating {
            locating = true
            failure = nil
            updates.start()
            if let fix = seed() { deliver(fix) }
        } else if !want, locating {
            locating = false
            failure = nil
            updates.stop()
            if !authorizationChanged { sink.clear() }
        }
    }
}
