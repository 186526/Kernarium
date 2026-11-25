// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

struct GuestRunClockObserverTests {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }

    @Test func anObserverHearsEveryResumeAfterAPauseAndNothingElse() {
        let clock = GuestRunClock()
        let heard = Count()
        let remove = clock.observeResume { heard.bump() }
        // A running clock does not resume.
        clock.resume()
        #expect(heard.count == 0)
        clock.pause()
        clock.pause()
        #expect(heard.count == 0)
        clock.resume()
        #expect(heard.count == 1)
        clock.resume()
        #expect(heard.count == 1)
        clock.pause()
        clock.resume()
        #expect(heard.count == 2)
        // Removed, it hears no more; the clock itself is not changed by the observation.
        remove()
        clock.pause()
        clock.resume()
        #expect(heard.count == 2 && !clock.isPaused)
    }
}
