// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore
import AndariumCoreTestSupport

/// What the bridge admits from a radio that talks a lot: events that are not state are bounded where they come in,
/// and state (a connect result, a disconnect) is never lost behind them.
struct BluetoothBridgeAdmissionTests {
    /// A radio that floods the bridge from inside its own calls, as a radio that breaks the seam's contract may.
    private final class FloodingRadio: BluetoothRadio {
        weak var events: (any BluetoothRadioEvents)?
        var floodBeforeConnect = 0

        func setScanning(_ on: Bool, allowDuplicates: Bool) {}
        func connect(_ peer: PeerKey, _ operation: RadioOperation) {
            for number in 0..<floodBeforeConnect {
                events?.radioAdvertisement(Advertisement(peer: PeerKey(bytes: [UInt8(number & 0xff), UInt8(number >> 8), 7])))
            }
            events?.radioConnected(peer, operation)
        }
        func cancelConnect(_ peer: PeerKey, _ operation: RadioOperation) {}
        func disconnect(_ peer: PeerKey, _ operation: RadioOperation) {}
        func discover(_ peer: PeerKey, _ operation: RadioOperation) {}
        func read(_ peer: PeerKey, _ attribute: AttributeID) {}
        func write(_ peer: PeerKey, _ attribute: AttributeID, _ value: [UInt8], withResponse: Bool) {}
        func setNotify(_ peer: PeerKey, _ characteristic: AttributeID, _ on: Bool) {}
        func readRSSI(_ peer: PeerKey) {}
        func canSendWriteWithoutResponse(_ peer: PeerKey) -> Bool { false }
        func maximumWriteLength(_ peer: PeerKey, withResponse: Bool) -> Int { 0 }
    }

    private final class RecordingEvents: HciLinkEvents {
        var connected: [HciConnectAttempt] = []
        var reports = 0
        func linkAdvertisement(_ report: HciAdvertisingReport) { reports += 1 }
        func linkConnected(_ attempt: HciConnectAttempt) -> UInt16? {
            connected.append(attempt)
            return nil
        }
        func linkConnectFailed(_ attempt: HciConnectAttempt) {}
        func linkDisconnected(handle: UInt16, reason: UInt8) {}
        func linkACL(handle: UInt16, pdu: [UInt8]) -> Bool { true }
        func linkReleaseCredit(handle: UInt16) {}
        func linkRSSI(handle: UInt16, rssi: Int8) {}
    }

    private func make() -> (BluetoothBridge, FloodingRadio, RecordingEvents, run: () -> Void) {
        var posts: [() -> Void] = []
        let radio = FloodingRadio()
        let bridge = BluetoothBridge(radio: radio, salt: BridgeRig.salt, clock: { 0 }, post: { posts.append($0) })
        let recorder = RecordingEvents()
        bridge.events = recorder
        radio.events = bridge
        bridge.radioPower(.on)
        return (bridge, radio, recorder, { while !posts.isEmpty { posts.removeFirst()() } })
    }

    @Test func aConnectResultBehindAFloodOfAdvertisementsFromInsideTheConnectIsStillTold() {
        let (bridge, radio, recorder, run) = make()
        let peer = PeerKey(bytes: [1, 2, 3])
        bridge.radioAdvertisement(Advertisement(peer: peer))
        run()
        radio.floodBeforeConnect = 5000
        #expect(bridge.connect(BridgeRig.address(of: peer), attempt: HciConnectAttempt(raw: 1)))
        run()
        // The state event after the flood was not dropped.
        // The flood past the deferral cap was dropped at the door, and of the rest the reports past the queue's bound.
        #expect(bridge.counters.radioEventsDropped == 5000 - BluetoothLimits.queuedAdvertisementReports)
        // (one more report than the queue holds: the peer heard before the flood)
        #expect(recorder.reports == BluetoothLimits.queuedAdvertisementReports + 1)
        #expect(recorder.connected == [HciConnectAttempt(raw: 1)])
    }

    @Test func advertisementReportsWaitingForThePostAreBounded() {
        var posts: [() -> Void] = []
        let radio = FloodingRadio()
        let bridge = BluetoothBridge(radio: radio, salt: BridgeRig.salt, clock: { 0 }, post: { posts.append($0) })
        let recorder = RecordingEvents()
        bridge.events = recorder
        radio.events = bridge
        bridge.radioPower(.on)
        // The posted work does not run while the radio keeps talking.
        for _ in 0..<5000 { bridge.radioAdvertisement(Advertisement(peer: PeerKey(bytes: [9, 9, 9]))) }
        #expect(bridge.counters.radioEventsDropped == 5000 - BluetoothLimits.queuedAdvertisementReports)
        #expect(bridge.memoryUse < 64 * 1024)
        while !posts.isEmpty { posts.removeFirst()() }
        #expect(recorder.reports == BluetoothLimits.queuedAdvertisementReports)
        // Once the posted work has run, reports are admitted again.
        bridge.radioAdvertisement(Advertisement(peer: PeerKey(bytes: [9, 9, 9])))
        while !posts.isEmpty { posts.removeFirst()() }
        #expect(recorder.reports == BluetoothLimits.queuedAdvertisementReports + 1)
    }

    // MARK: Reports and resets

    private func advertise(_ rig: BridgeRig, _ key: PeerKey, times: Int = 1) {
        for _ in 0..<times { rig.bridge.radioAdvertisement(Advertisement(peer: key, rssi: -40, localName: "Ad")) }
    }

    @Test func aResetThatDiscardsPostedReportsReleasesTheirReservations() {
        let cap = BluetoothLimits.queuedAdvertisementReports
        // A burst as long as the bound waits for the post when the guest's Reset arrives, by either way of resetting.
        for byControllerReset in [true, false] {
            let rig = BridgeRig()
            let key = BridgeRig.key(9)
            advertise(rig, key, times: cap)
            if byControllerReset { rig.send(.command(opcode: 0x0c03, parameters: [])) } else { rig.bridge.reset() }
            rig.settle()
            _ = rig.takeEvents()
            let dropped = rig.bridge.counters.radioEventsDropped
            advertise(rig, key)
            rig.settle()
            #expect(rig.bridge.counters.radioEventsDropped == dropped)
        }
    }

    @Test func fewReportsWaitingAtEachOfManyResetsDoNotAddUp() {
        let rig = BridgeRig()
        let key = BridgeRig.key(9)
        for cycle in 0..<86 {
            advertise(rig, key, times: 3)
            if cycle % 2 == 0 {
                rig.send(.command(opcode: 0x0c03, parameters: []))
            } else {
                rig.send(.control(.closed, body: []))
                rig.send(.control(.open, body: []))
            }
            rig.settle()
        }
        _ = rig.takeEvents()
        let dropped = rig.bridge.counters.radioEventsDropped
        for _ in 0..<5 {
            advertise(rig, key)
            rig.settle()
        }
        #expect(rig.bridge.counters.radioEventsDropped == dropped)
    }

    @Test func theSightingOfAPeerAPendingConnectWaitsForReachesItWhateverTheReportQueueHolds() {
        let rig = BridgeRig()
        // A peer the guest remembers but the bridge never heard: the connect waits for its sighting, and the scan
        // that learns it is all the radio is asked for.
        let box = rig.add(ScriptedPeripheral.box(key: BridgeRig.key(1)), heard: false)
        box.present = false
        _ = rig.takeEvents()
        rig.send(.command(opcode: 0x200d, parameters: BluetoothRig.createConnection(peer: BridgeRig.address(of: box.key))))
        rig.settle()
        #expect(rig.radio.calls.contains(.scanning(true, allowDuplicates: false)))
        #expect(!rig.radio.calls.contains(.connect(box.key)))
        // The report queue is full of other peers when the wanted one is heard.
        for number in 0..<BluetoothLimits.queuedAdvertisementReports {
            rig.bridge.radioAdvertisement(Advertisement(peer: PeerKey(bytes: [UInt8(number & 0xff), UInt8(number >> 8), 5])))
        }
        box.present = true
        rig.bridge.radioAdvertisement(Advertisement(peer: box.key, localName: "Box"))
        // The sighting is state: it was not dropped, and a repeat of it is data again.
        #expect(rig.bridge.counters.radioEventsDropped == 0)
        rig.settle()
        #expect(rig.radio.calls.contains(.connect(box.key)))
        #expect(rig.takeEvents().compactMap(BridgeRig.connectionHandle).count == 1)
    }

    @Test func repeatedSightingsOfAWantedPeerBeyondTheFirstFaceTheReportBound() {
        let rig = BridgeRig()
        let box = rig.add(ScriptedPeripheral.box(key: BridgeRig.key(1)), heard: false)
        box.present = false
        rig.radio.silent.insert(box.key)
        rig.send(.command(opcode: 0x200d, parameters: BluetoothRig.createConnection(peer: BridgeRig.address(of: box.key))))
        rig.settle()
        let cap = BluetoothLimits.queuedAdvertisementReports
        for _ in 0..<(cap + 100) { rig.bridge.radioAdvertisement(Advertisement(peer: box.key)) }
        // The first is kept apart; of the rest the bound lets `cap` through.
        #expect(rig.bridge.counters.radioEventsDropped == 99)
    }

    // MARK: What is copied of a large tree or value

    @Test func aHugeTreeGivesATableOfTheFirstSixtyFourServicesAndCountsTheRest() {
        let services = (0..<100_000).map { AttributeTree.Service(uuid: BluetoothUUID(short: UInt16(0x2000 + $0 % 0x1000))) }
        let table = AttTable(tree: AttributeTree(peerName: "Many", services: services))
        #expect(table.omitted == 100_000 - BluetoothLimits.tableServices)
        #expect(table.entries.filter(\.isService).count == BluetoothLimits.tableServices + 2)
    }

    @Test func aTreeIsBoundedAtTheDoorAndASmallOneIsKeptAsItIs() {
        let descriptor = AttributeTree.Descriptor(id: AttributeID(raw: 1), uuid: BluetoothUUID(short: 0x2901))
        let characteristic = AttributeTree.Characteristic(
            id: AttributeID(raw: 2), uuid: BluetoothUUID(short: 0x2a00), properties: 0x02,
            descriptors: [AttributeTree.Descriptor](repeating: descriptor, count: 100))
        let service = AttributeTree.Service(
            uuid: BluetoothUUID(short: 0x1234), characteristics: [AttributeTree.Characteristic](repeating: characteristic, count: 5000))
        let tree = AttributeTree(peerName: "Big", services: [AttributeTree.Service](repeating: service, count: 500))
        let bounded = tree.bounded()
        #expect(bounded.services.count == BluetoothLimits.tableServices + 2)
        #expect(bounded.services.allSatisfy { $0.characteristics.count == BluetoothLimits.attributeHandles })
        #expect(bounded.services[0].characteristics.allSatisfy { $0.descriptors.count == BluetoothLimits.descriptorsPerCharacteristic })
        #expect(bounded.peerName == "Big")
        let small = AttributeTree(peerName: "Small", services: [service].map { var kept = $0; kept.characteristics = []; return kept })
        #expect(small.bounded() == small)
    }

    @Test func aServiceDataValueThatCannotFitIsDroppedAndCountedWhileOneThatFitsIsKept() {
        let uuid = BluetoothUUID(short: 0xfeaa)
        let huge = Advertisement(
            peer: BridgeRig.key(1), serviceData: [Advertisement.ServiceData(uuid: uuid, data: [UInt8](repeating: 1, count: 1_000_000))])
        let synthesized = Advertising.synthesize(huge)
        #expect(synthesized.dropped == 1)
        #expect(!synthesized.data.contains(0x16) && synthesized.scanResponse.isEmpty)
        let fits = Advertisement(peer: BridgeRig.key(1), serviceData: [Advertisement.ServiceData(uuid: uuid, data: [1, 2, 3])])
        #expect(Advertising.synthesize(fits).dropped == 0)
    }
}
