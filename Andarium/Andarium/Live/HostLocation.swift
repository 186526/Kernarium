// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreLocation
import Foundation

/// The device's position, read from Core Location for the guest's GNSS
/// receiver. It reads only while the session says so (`LocationSession`), at
/// the best accuracy and with no distance filter, in the foreground, and never
/// asks for background access: no Always authorization, no background mode and
/// no background activity session.
///
/// A position carries no mark of the accuracy iOS granted when it was
/// measured, and the manager may hand over one that predates a change (its
/// last position, or a batch still on its way). The class a position gets is
/// the grant now, and it is used only if the history of the grant admits its
/// time (`LocationGrantHistory`): under reduced accuracy that is a position
/// measured since this application first saw the grant.
@MainActor
final class HostLocation: LocationUpdates {
    let access: SystemLocationAccess
    /// Where each position goes (the session's `deliver`).
    var deliver: (@MainActor (LocationFix) -> Void)?
    /// Where each failure to read a position goes (the session's `failed`).
    var failed: (@MainActor (LocationFailure) -> Void)?

    /// What has been observed of the accuracy grant, kept across runs.
    private var grant: LocationGrantHistory
    private let defaults: UserDefaults
    static let grantKey = "locationGrantHistory"

    init(access: SystemLocationAccess? = nil, defaults: UserDefaults = .standard) {
        let access = access ?? SystemLocationAccess()
        self.access = access
        self.defaults = defaults
        grant = defaults.data(forKey: Self.grantKey)
            .flatMap { try? JSONDecoder().decode(LocationGrantHistory.self, from: $0) } ?? LocationGrantHistory()
        let manager = access.manager
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        // A device that stands still must not stop the positions. A position
        // that stays unchanged is simply not delivered again: the guest's
        // receiver holds the newest one (`LocationSession`).
        manager.pausesLocationUpdatesAutomatically = false
        access.delivered = { [weak self] locations in
            guard let self, let fix = fix(delivering: locations, reduced: reducedNow(), at: Date()) else { return }
            deliver?(fix)
        }
        access.authorizationObserved = { [weak self] in
            guard let self else { return }
            _ = observeGrant(reduced: reducedNow(), at: Date())
        }
        // What the grant is as the application starts, and whether it changed
        // while it was away.
        observeGrant(reduced: reducedNow(), at: Date())
        access.failed = { [weak self] error in
            guard let self, let failure = Self.failure(from: error) else { return }
            failed?(failure)
        }
    }

    func start() {
        access.manager.startUpdatingLocation()
    }

    func stop() {
        access.manager.stopUpdatingLocation()
    }

    /// The position the manager last read, tagged by the accuracy iOS grants
    /// now, when its time is one the grant's history admits.
    func lastKnown() -> LocationFix? {
        fix(lastKnown: access.manager.location, reduced: reducedNow(), at: Date())
    }

    private func reducedNow() -> Bool {
        access.manager.accuracyAuthorization == .reducedAccuracy
    }

    /// Records the grant seen at `date`, and keeps the record.
    @discardableResult
    private func observeGrant(reduced: Bool, at date: Date) -> Bool {
        let changed = grant.observe(approximate: reduced, at: date)
        if changed, let data = try? JSONEncoder().encode(grant) { defaults.set(data, forKey: Self.grantKey) }
        return changed
    }

    /// The fix a batch of positions makes under the grant seen at `date`: the
    /// newest the history admits, or none when none was measured under it.
    func fix(delivering locations: [CLLocation], reduced: Bool, at date: Date) -> LocationFix? {
        observeGrant(reduced: reduced, at: date)
        guard let newest = locations.last(where: { grant.admits(measuredAt: $0.timestamp) }) else { return nil }
        return Self.fix(from: newest, approximate: reduced)
    }

    /// The fix the manager's last position makes, if the history admits it.
    func fix(lastKnown location: CLLocation?, reduced: Bool, at date: Date) -> LocationFix? {
        observeGrant(reduced: reduced, at: date)
        guard let location, grant.admits(measuredAt: location.timestamp) else { return nil }
        return Self.fix(from: location, approximate: reduced)
    }

    /// What the session needs from an error of the manager: iOS refused, or
    /// cannot place the device now. Any other error is about something the
    /// session does not ask for.
    static func failure(from error: Error) -> LocationFailure? {
        guard let code = (error as? CLError)?.code else { return nil }
        switch code {
        case .denied: return .denied
        case .locationUnknown, .network: return .unavailable
        default: return nil
        }
    }

    /// The fix a position makes, tagged approximate when iOS had reduced the
    /// accuracy as it delivered it.
    static func fix(from location: CLLocation, approximate: Bool) -> LocationFix? {
        LocationFix(
            LocationReading(
                timestamp: location.timestamp, latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude, altitude: location.altitude,
                ellipsoidalAltitude: location.ellipsoidalAltitude,
                horizontalAccuracy: location.horizontalAccuracy, verticalAccuracy: location.verticalAccuracy,
                speed: location.speed, speedAccuracy: location.speedAccuracy, course: location.course,
                courseAccuracy: location.courseAccuracy),
            approximate: approximate)
    }
}

/// The guest's GNSS receiver in the runtime: each fix goes in whole, and a
/// clear drops what the receiver holds. The runtime answers -ENODEV when no
/// guest with a receiver runs, which is not an error here.
@MainActor
final class RuntimeLocationSink: LocationSink {
    func report(_ fix: LocationFix) {
        var runtime = Self.runtimeFix(fix)
        _ = kernarium_runtime_loader_report_location(&runtime)
    }

    func clear() {
        _ = kernarium_runtime_loader_report_location(nil)
    }

    /// The runtime's fix for a position: a flag for each field that is valid.
    static func runtimeFix(_ fix: LocationFix) -> kernarium_runtime_location_fix {
        var runtime = kernarium_runtime_location_fix()
        runtime.struct_size = UInt32(MemoryLayout<kernarium_runtime_location_fix>.size)
        runtime.utc_ns = fix.utcNanoseconds
        runtime.latitude = fix.latitude
        runtime.longitude = fix.longitude
        var flags: UInt32 = fix.approximate ? UInt32(KERNARIUM_RUNTIME_LOCATION_APPROXIMATE) : 0
        func set(_ value: Double?, _ flag: Int, _ field: inout Double) {
            guard let value else { return }
            field = value
            flags |= UInt32(flag)
        }
        set(fix.altitude, Int(KERNARIUM_RUNTIME_LOCATION_HAS_ALTITUDE), &runtime.altitude)
        set(fix.ellipsoidalAltitude, Int(KERNARIUM_RUNTIME_LOCATION_HAS_ELLIPSOIDAL_ALTITUDE), &runtime.ellipsoidal_altitude)
        set(fix.horizontalAccuracy, Int(KERNARIUM_RUNTIME_LOCATION_HAS_HORIZONTAL_ACCURACY), &runtime.horizontal_accuracy)
        set(fix.verticalAccuracy, Int(KERNARIUM_RUNTIME_LOCATION_HAS_VERTICAL_ACCURACY), &runtime.vertical_accuracy)
        set(fix.speed, Int(KERNARIUM_RUNTIME_LOCATION_HAS_SPEED), &runtime.speed)
        set(fix.speedAccuracy, Int(KERNARIUM_RUNTIME_LOCATION_HAS_SPEED_ACCURACY), &runtime.speed_accuracy)
        set(fix.course, Int(KERNARIUM_RUNTIME_LOCATION_HAS_COURSE), &runtime.course)
        set(fix.courseAccuracy, Int(KERNARIUM_RUNTIME_LOCATION_HAS_COURSE_ACCURACY), &runtime.course_accuracy)
        runtime.flags = flags
        return runtime
    }
}
