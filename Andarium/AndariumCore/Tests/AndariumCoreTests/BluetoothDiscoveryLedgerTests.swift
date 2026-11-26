// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// The late answer of an abandoned discovery call is not the answer of the same call made later.
struct BluetoothDiscoveryLedgerTests {
    private typealias Ledger = DiscoveryLedger<Int>
    private typealias Chain = DiscoveryChain<Int>
    private let second = BluetoothLimits.nanosecondsPerSecond

    @Test func anAnswerToACallThatWasMadeOnceGoesToTheChain() {
        var ledger = Ledger()
        #expect(ledger.issue(.discoverServices, at: 0) == .now)
        #expect(ledger.callback(.discoverServices, at: second) == .chain)
        #expect(ledger.isEmpty)
        // A callback nobody asked for is the chain's to ignore.
        #expect(ledger.callback(.discoverServices, at: second) == .chain)
    }

    @Test func aNewChainWaitsForTheLateAnswerOfTheAbandonedCallAndThenMakesItsOwn() {
        var ledger = Ledger()
        #expect(ledger.issue(.discoverServices, at: 0) == .now)
        // The chain was abandoned (a timeout, a disconnection) with the call outstanding; a new chain wants it.
        #expect(ledger.issue(.discoverServices, at: 5 * second) == .deferred)
        // The late answer is drained, and the new chain's call is made at once.
        #expect(ledger.callback(.discoverServices, at: 6 * second) == .drained(issue: .discoverServices))
        #expect(ledger.drained == 1)
        // The answer to the new chain's call is the chain's own.
        #expect(ledger.callback(.discoverServices, at: 7 * second) == .chain)
        #expect(ledger.isEmpty)
    }

    @Test func aDifferentCallIsNotHeldBack() {
        var ledger = Ledger()
        #expect(ledger.issue(.discoverServices, at: 0) == .now)
        #expect(ledger.issue(.discoverCharacteristics(7), at: 0) == .now)
        #expect(ledger.issue(.discoverCharacteristics(8), at: 0) == .now)
        #expect(ledger.issue(.discoverCharacteristics(7), at: 1) == .deferred)
        #expect(ledger.callback(.discoverCharacteristics(8), at: 2) == .chain)
    }

    @Test func aChainAbandonedWhileItWaitsMakesNoCallWhenTheLateAnswerComes() {
        var ledger = Ledger()
        _ = ledger.issue(.discoverServices, at: 0)
        #expect(ledger.issue(.discoverServices, at: 1) == .deferred)
        ledger.cancelDeferred()
        #expect(ledger.callback(.discoverServices, at: 2) == .chain)
        #expect(ledger.isEmpty)
    }

    @Test func aCallNoAnswerCameForIsForgottenAndTheBoundHolds() {
        var ledger = Ledger()
        _ = ledger.issue(.discoverServices, at: 0)
        #expect(ledger.issue(.discoverServices, at: Ledger.expiry - 1) == .deferred)
        #expect(ledger.issue(.discoverServices, at: Ledger.expiry) == .now)
        var again = Ledger()
        for token in 0..<100 { _ = again.issue(.discoverCharacteristics(token), at: UInt64(token)) }
        #expect(again.outstandingCount <= Ledger.kept)
    }

    /// The chain and the ledger as the Live radio uses them: the abandoned chain's late answer, an error of the
    /// disconnection that ended it, must not fail the discovery of the next connection.
    @Test func aLateErrorOfAnAbandonedDiscoveryDoesNotFailTheNextOne() {
        var ledger = Ledger()
        var chain = Chain(peerName: nil)
        var calls: [Chain.Step] = []
        func issue(_ step: Chain.Step, at now: UInt64) {
            if ledger.issue(step, at: now) == .now { calls.append(step) }
        }
        // The first discovery calls the peripheral and is abandoned by the disconnection.
        issue(chain.start(), at: 0)
        chain = Chain(peerName: nil)
        // The link is made again and the next discovery starts.
        issue(chain.start(), at: second)
        #expect(calls == [.discoverServices])
        // The first call's error arrives: drained, not the next chain's.
        guard case .drained(let again) = ledger.callback(.discoverServices, at: 2 * second) else {
            Issue.record("the late answer was passed to the chain")
            return
        }
        #expect(again == .discoverServices)
        calls.append(.discoverServices)
        #expect(chain.isRunning)
        // The next call's own answer is the chain's.
        #expect(ledger.callback(.discoverServices, at: 3 * second) == .chain)
        let outcome = chain.servicesDiscovered([], total: 0, error: nil)
        guard case .finished = outcome else {
            Issue.record("the chain did not finish")
            return
        }
        #expect(calls == [.discoverServices, .discoverServices])
    }
}
