// SPDX-License-Identifier: GPL-2.0-or-later

import CallKit
import Foundation

/// Whether a call is connected now, as the system says it. The audio session
/// tells an application that a call began, and that it ended, only while the
/// application runs through it: one suspended behind the screen hears the
/// beginning and never the end, and a call that does not take the audio
/// session is not heard at all. The policy asks at every input
/// (`MediaBackground.callActive`), and a guest is kept running only while the
/// answer is no.
@MainActor
final class LiveCallProbe: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()

    override init() {
        super.init()
        // The observer keeps its list of calls current for a delegate.
        observer.setDelegate(self, queue: .main)
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {}

    /// Whether any call has begun and not ended; nil where the system has no
    /// calls to ask about (an iPad application on a Mac).
    var isCallConnected: Bool? {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        return observer.calls.contains { !$0.hasEnded }
    }
}
