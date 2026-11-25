// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The boot of a guest whose application is behind the screen when the start
/// is ready (the person left during the disk's or the key's preparation): the
/// policy has paused such a guest and asked the runtime to quiesce it, and the
/// runtime, which has no guest yet, answers "no guest". Its first kernel would
/// then run while iOS still schedules the application and the controller
/// reports the guest paused. The run's thread waits here instead, and the
/// return to the foreground, which resumes the guest, or a stop lets it go.
nonisolated final class LaunchHold: @unchecked Sendable {
    private let condition = NSCondition()
    private var held: Bool

    init(held: Bool) {
        self.held = held
    }

    /// Whether the boot may go.
    var isOpen: Bool { condition.withLock { !held } }

    /// Lets the boot go.
    func open() {
        condition.withLock {
            held = false
            condition.broadcast()
        }
    }

    /// Blocks the run's own thread until the boot may go.
    func wait() {
        condition.withLock {
            while held { condition.wait() }
        }
    }
}
