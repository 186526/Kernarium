// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Which accuracy iOS had granted when a position was measured. A position
/// carries no such tag, and the system may hand over one measured before the
/// person reduced Precise Location (the last known position, or a batch that
/// was still on its way), which must never reach the guest as the approximate
/// position the person allows. The history is what the application has
/// observed of the grant, and a position is judged by when it was measured:
///
/// - Under the full grant any position is fine: the guest gets no more than
///   the person allows, whatever the position's own class.
/// - Under the reduced grant only a position measured since the application
///   first saw that grant is: it is the one the system reduced. Anything
///   earlier is of uncertain origin and is not used.
///
/// The record is kept across runs, so a position measured under the reduced
/// grant in an earlier run is still known to be one; a grant that changed
/// while the application was away is seen at launch, and starts a new period.
public struct LocationGrantHistory: Equatable, Sendable, Codable {
    /// Whether the grant last observed is the reduced one; nil before any.
    public private(set) var approximate: Bool?
    /// When the application first saw that grant hold.
    public private(set) var since: Date?

    public init() {}

    public init(approximate: Bool, since: Date) {
        self.approximate = approximate
        self.since = since
    }

    /// Records what iOS grants at `date`. A change starts a new period; the
    /// same grant again changes nothing. True when it changed.
    @discardableResult
    public mutating func observe(approximate reduced: Bool, at date: Date) -> Bool {
        guard approximate != reduced else { return false }
        approximate = reduced
        since = date
        return true
    }

    /// Whether a position measured at `measured` may be handed to the guest
    /// under the grant observed now. Nothing is admitted before a grant has
    /// been observed.
    public func admits(measuredAt measured: Date) -> Bool {
        guard let approximate, let since else { return false }
        return !approximate || measured >= since
    }
}
