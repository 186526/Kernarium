// SPDX-License-Identifier: GPL-2.0-or-later
#if ANDARIUM_BLUETOOTH

import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// What the app's Bluetooth run says of itself, with iOS's authorization and the device set by the test.
struct BluetoothRunTests {
    private func run(authorization: BluetoothAuthorization = .allowedAlways, simulator: Bool = false) -> BluetoothRun {
        BluetoothRun(
            identityFile: { URL(fileURLWithPath: "/nonexistent/identity.json") }, authorization: { authorization },
            simulator: simulator)
    }

    @Test func whatTheRunAskedForIsStillItsFactAfterTheRunEnded() {
        let run = run()
        #expect(run.begin(switchOn: true, releaseOffers: true))
        run.end()
        #expect(run.requested)
        // The next run says its own.
        #expect(!run.begin(switchOn: false, releaseOffers: true))
        run.end()
        #expect(!run.requested)
    }

    @Test func aRunAsksOnlyWithEveryConditionIncludingAnAllowedDeviceThatIsNotTheSimulator() {
        #expect(!run(simulator: true).begin(switchOn: true, releaseOffers: true))
        #expect(!run(authorization: .denied).begin(switchOn: true, releaseOffers: true))
        #expect(!run().begin(switchOn: true, releaseOffers: false))
        #expect(run().begin(switchOn: true, releaseOffers: true))
    }
}

#endif
