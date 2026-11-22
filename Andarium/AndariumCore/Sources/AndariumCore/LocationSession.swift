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
/// stays live (see the GNSS device's README). Whether a position may reach
/// the guest is judged on the monotonic clock, never by comparing the wall
/// clock's times: the instant a position was measured is the monotonic now
/// less how far its time lies behind the wall clock when the session first
/// sees it, and it keeps that instant. Whatever withdraws the position (the
/// person's switch going off, the access changing or going, a refusal, the
/// run ending) and every step of the wall clock sets one trusted-after instant,
/// which only moves forward; a position measured at or before it (the
/// system's last known, one still queued, one whose time cannot be told from
/// another epoch of the wall clock) is neither seeded nor delivered, and only
/// one measured later is. A pause that withdraws nothing of the person's
/// (Andarium leaving the front, the guest stopping its receiver) keeps the
/// claim. A refusal the system reports ends the reading until the access
/// changes. A device the system cannot place right now keeps the position the
/// receiver holds. A failure shows in `failure` until a position is accepted or
/// a reading starts or ends.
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
    private let clocks: LocationClocks
    /// Positions measured at or before this instant (monotonic nanoseconds)
    /// are no longer the guest's to have. It only moves forward.
    private var trustedAfter: Int64?
    /// Both clocks as last read, to tell a step of the wall clock.
    private var observed: (wall: Int64, monotonic: Int64)?
    /// A cached position measured at or before this wall time (UTC
    /// nanoseconds) may belong to either side of a backward step of the wall
    /// clock, which has covered it twice.
    private var ambiguousUpTo: Int64?
    /// The instant each position was first seen to have been measured at.
    private var instants: [LocationFix.Measurement: Int64] = [:]
    private var instantOrder: [LocationFix.Measurement] = []
    private static let remembered = 16
    /// A step of the wall clock smaller than this is a slew, not a step.
    private static let clockStepNanoseconds: Int64 = 2_000_000_000
    /// How far ahead of the wall clock a position's time may lie (the system's
    /// own clocks differ a little) before it is of an epoch that has passed.
    private static let futureNanoseconds: Int64 = 1_000_000_000

    /// A reduced position is never finer than this many meters. A last known
    /// position that claims to be finer, tagged approximate, is an older
    /// precise one and is never handed to the guest as the person's
    /// approximate location.
    public static let reducedAccuracyFloor = 1_000.0

    /// `clocks` are the two clocks a position is judged by; a test gives its
    /// own.
    public init(updates: any LocationUpdates, sink: any LocationSink, clocks: LocationClocks = .system) {
        self.updates = updates
        self.sink = sink
        self.clocks = clocks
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
        observeClocks()
        let changed = authorization != self.authorization
        if changed { deniedUnder = nil }
        // The person's claim on what was read ends with the switch, with the
        // access (the first answer is not a change of it: nothing could have
        // been read before), and with the run.
        let changedAccess = changed && self.authorization != .notDetermined
        if changedAccess || (switchOn && !enabled) || (self.running && !running) { distrust() }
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

    /// The wall clock was set (the system says so). What was judged by it is
    /// in doubt: only a position measured from now on is trusted.
    public func clockChanged() {
        observeClocks()
        distrust()
    }

    /// A position iOS read, which is the receiver's only while all the
    /// conditions hold, its class is the one iOS grants now and it was
    /// measured after the claim last ended.
    public func deliver(_ fix: LocationFix) {
        deliver(fix, cached: false)
    }

    private func deliver(_ fix: LocationFix, cached: Bool) {
        observeClocks()
        let instant = measurementInstant(of: fix)
        guard locating, fix.approximate == authorization.isApproximate,
            isTrusted(fix, instant: instant, cached: cached)
        else { return }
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
        observeClocks()
        guard locating, self.failure != failure else { return }
        self.failure = failure
        guard failure == .denied else { return }
        distrust()
        sink.clear()
        deniedUnder = authorization
        locating = false
        updates.stop()
    }

    private var wanted: Bool {
        switchOn && authorization.allowsLocating && foreground && running && receiverPowered
            && deniedUnder == nil
    }

    private func distrust() {
        let now = clocks.monotonic()
        trustedAfter = max(trustedAfter ?? now, now)
    }

    /// Reads both clocks, and when the wall clock has moved by more than the
    /// monotonic clock since the last time, it has been set: nothing measured
    /// until now can be told from another epoch of it.
    private func observeClocks() {
        let wall = clocks.wall()
        let monotonic = clocks.monotonic()
        defer { observed = (wall, monotonic) }
        guard let last = observed else { return }
        let expected = last.wall + (monotonic - last.monotonic)
        let step = wall - expected
        guard step > Self.clockStepNanoseconds || step < -Self.clockStepNanoseconds else { return }
        distrust()
        // Backwards, the times between where it now is and where it was have
        // been the wall clock's twice.
        if step < 0 { ambiguousUpTo = max(ambiguousUpTo ?? expected, expected) }
    }

    /// The instant on the monotonic clock `fix` was measured at, as it first
    /// appeared: the monotonic now less how far its time lies behind the wall
    /// clock. A time further ahead of the wall clock than the clocks can
    /// differ belongs to an epoch that has passed, and is no instant.
    private func measurementInstant(of fix: LocationFix) -> Int64? {
        let key = fix.measurement
        if let known = instants[key] { return known == .min ? nil : known }
        let age = clocks.wall() - fix.utcNanoseconds
        let instant: Int64 = age < -Self.futureNanoseconds ? .min : clocks.monotonic() - max(age, 0)
        instants[key] = instant
        instantOrder.append(key)
        if instantOrder.count > Self.remembered { instants[instantOrder.removeFirst()] = nil }
        return instant == .min ? nil : instant
    }

    /// Whether `fix`, measured at `instant`, is trusted: after the last time
    /// the claim ended, and for a cached one not in a stretch of the wall clock
    /// that has been its own twice.
    private func isTrusted(_ fix: LocationFix, instant: Int64?, cached: Bool) -> Bool {
        guard let instant else { return false }
        if let trustedAfter, instant <= trustedAfter { return false }
        if cached, let ambiguousUpTo, fix.utcNanoseconds <= ambiguousUpTo { return false }
        return true
    }

    /// The last known position, when the guest may have it as the position
    /// of the class iOS grants now.
    private func seed() -> LocationFix? {
        guard let fix = updates.lastKnown(), fix.approximate == authorization.isApproximate else { return nil }
        observeClocks()
        guard isTrusted(fix, instant: measurementInstant(of: fix), cached: true) else { return nil }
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
            if let fix = seed() { deliver(fix, cached: true) }
        } else if !want, locating {
            locating = false
            failure = nil
            updates.stop()
            if !authorizationChanged { sink.clear() }
        }
    }
}

/// The two clocks a position is judged by. The wall clock (UTC, nanoseconds
/// since 1970) is the one positions are timed by and may be set; the
/// monotonic one (nanoseconds, counting the time the device sleeps) is never
/// set.
public struct LocationClocks: Sendable {
    public var wall: @MainActor () -> Int64
    public var monotonic: @MainActor () -> Int64

    public init(wall: @escaping @MainActor () -> Int64, monotonic: @escaping @MainActor () -> Int64) {
        self.wall = wall
        self.monotonic = monotonic
    }

    public static let system = LocationClocks(
        wall: { Int64(clock_gettime_nsec_np(CLOCK_REALTIME)) },
        monotonic: { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) })
}
