// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// How snapshots reach the owner, and how the stream to the guest is opened.
struct BluetoothSnapshotMailboxTests {
    @Test func aThousandSnapshotsMakeOneScheduledDeliveryAndTheLastOneIsTheOneTaken() {
        let mailbox = SnapshotMailbox<Int>()
        let run = mailbox.beginRun()
        var schedules = 0
        for value in 1...1000 where mailbox.post(value, run: run) { schedules += 1 }
        #expect(schedules == 1)
        #expect(mailbox.take() == 1000)
        // The next snapshot schedules a delivery again, and nothing is left to take twice.
        #expect(mailbox.take() == nil)
        #expect(mailbox.post(1001, run: run))
        #expect(mailbox.take() == 1001)
    }

    @Test func theLastSnapshotOfARunThatEndedCannotOverwriteTheNextRunsNorWaitForIt() {
        let mailbox = SnapshotMailbox<String>()
        let first = mailbox.beginRun()
        #expect(mailbox.post("first run, terminal", run: first))
        // The next run begins before the owner's queue delivered it.
        let second = mailbox.beginRun()
        #expect(second != first)
        #expect(mailbox.take() == nil)
        // A late post of the first run is refused; the second's is kept, and is what is delivered.
        #expect(!mailbox.post("first run, late", run: first))
        #expect(mailbox.post("second run", run: second))
        #expect(!mailbox.post("first run, later", run: first))
        #expect(mailbox.take() == "second run")
    }

    @Test func aDeliveryAlreadyScheduledWhenARunBeginsDeliversTheNextRunsSnapshot() {
        let mailbox = SnapshotMailbox<Int>()
        let first = mailbox.beginRun()
        #expect(mailbox.post(1, run: first))
        let second = mailbox.beginRun()
        // The delivery that the first run scheduled is still to come: the second's post needs no other.
        #expect(!mailbox.post(2, run: second))
        #expect(mailbox.take() == 2)
    }

    // MARK: The opener

    private final class Queue: @unchecked Sendable {
        var blocks: [@Sendable () -> Void] = []
        func runAll() {
            while !blocks.isEmpty { blocks.removeFirst()() }
        }
    }

    private final class Results: @unchecked Sendable {
        var values: [String: Int32?] = [:]
        var order: [String] = []
        func record(_ name: String, _ value: Int32?) {
            values[name] = .some(value)
            order.append(name)
        }
    }

    @Test func aRestartThatRacesAPendingOpenQueuesNoSecondOpenAndTheSupersededAttemptIsNotServed() {
        let queue = Queue()
        let results = Results()
        let counter = LockedCounter()
        let opener = SingleFlightOpener(
            post: { queue.blocks.append($0) }, open: { 100 + counter.next() }, discard: { _ in counter.discard() })
        // The first attempt is out (its open has not run), the boot restarts twice.
        opener.request { results.record("first", $0) }
        opener.request { results.record("second", $0) }
        opener.request { results.record("third", $0) }
        // One block of work, however many requests.
        #expect(queue.blocks.count == 1)
        #expect(results.values["second"] == .some(nil))
        queue.runAll()
        // The open that ran for the first attempt was made before the newest request: closed, and made again.
        #expect(opener.opens == 2)
        #expect(counter.discarded == 1)
        #expect(results.values["first"] == .some(nil))
        #expect(results.values["third"] == .some(101))
        #expect(results.order == ["second", "first", "third"])
        // Idle again: the next request starts new work.
        opener.request { results.record("fourth", $0) }
        #expect(queue.blocks.count == 1)
        queue.runAll()
        #expect(results.values["fourth"] == .some(102))
        #expect(opener.opens == 3)
    }

    @Test func aRequestWithNothingElseWaitingGetsTheDescriptorOfItsOwnOpen() {
        let queue = Queue()
        let results = Results()
        let opener = SingleFlightOpener(post: { queue.blocks.append($0) }, open: { 7 }, discard: { _ in })
        opener.request { results.record("only", $0) }
        queue.runAll()
        #expect(results.values["only"] == .some(7))
        #expect(opener.discarded == 0)
    }
}

/// Counts the opens a fake makes, from any thread.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: Int32 = 0
    private(set) var discarded = 0

    func next() -> Int32 {
        lock.withLock {
            defer { count += 1 }
            return count
        }
    }

    func discard() { lock.withLock { discarded += 1 } }
}
