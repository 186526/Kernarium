// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

// The seam between the Bluetooth bridge (L2CAP, ATT and the synthetic
// addresses, which this module builds) and the radio that reaches real
// peripherals: Core Bluetooth in the application, a scripted radio in the
// tests. Nothing here imports Core Bluetooth; the application's radio maps
// its own types onto these. The radio is not trusted: a peer's names, values,
// lengths and timing are data, and the bridge bounds each of them.

/// A Bluetooth UUID in its full 128-bit form, however short the radio's own
/// spelling was (Core Bluetooth gives 16, 32 or 128 bits).
public struct BluetoothUUID: Hashable, Sendable {
    private let high: UInt64
    private let low: UInt64

    /// The Bluetooth base UUID, `00000000-0000-1000-8000-00805f9b34fb`, as its
    /// low half and the high half's low 32 bits (the 16 or 32 bit value).
    private static let baseLow: UInt64 = 0x8000_0080_5f9b_34fb
    private static let baseHigh: UInt64 = 0x0000_0000_0000_1000

    public init(short value: UInt16) {
        high = BluetoothUUID.baseHigh | UInt64(value) << 32
        low = BluetoothUUID.baseLow
    }

    public init(short32 value: UInt32) {
        high = BluetoothUUID.baseHigh | UInt64(value) << 32
        low = BluetoothUUID.baseLow
    }

    /// 16 bytes, most significant first (the order of the text form).
    public init(bytes16 bytes: [UInt8]) {
        var padded = Array(bytes.prefix(16))
        while padded.count < 16 { padded.append(0) }
        high = padded[0..<8].reduce(0) { $0 << 8 | UInt64($1) }
        low = padded[8..<16].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// What Core Bluetooth's `CBUUID.data` holds: 2, 4 or 16 bytes, most
    /// significant first; nil for any other length.
    public init?(data: some Collection<UInt8>) {
        switch data.count {
        case 2:
            let bytes = Array(data)
            self.init(short: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        case 4:
            self.init(short32: Array(data).reduce(0) { $0 << 8 | UInt32($1) })
        case 16:
            self.init(bytes16: Array(data))
        default:
            return nil
        }
    }

    /// The 32 bit value when the UUID is derived from the base UUID.
    public var short32: UInt32? {
        guard low == BluetoothUUID.baseLow, high & 0xffff_ffff == BluetoothUUID.baseHigh else { return nil }
        return UInt32(high >> 32)
    }

    /// The 16 bit value when the UUID is derived from the base UUID.
    public var short: UInt16? {
        guard let value = short32, value <= 0xffff else { return nil }
        return UInt16(value)
    }

    /// The 16 bytes, most significant first.
    public var bytes16: [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: high >> UInt64(56 - 8 * $0)) }
            + (0..<8).map { UInt8(truncatingIfNeeded: low >> UInt64(56 - 8 * $0)) }
    }

    /// How ATT carries it: 2 bytes for a 16 bit UUID, else all 16 (a 32 bit
    /// UUID is sent in its 128 bit form), the least significant byte first.
    public var attBytes: [UInt8] {
        if let short { return [UInt8(short & 0xff), UInt8(short >> 8)] }
        return bytes16.reversed()
    }

    /// How an advertising data structure carries it: the 16 bit, 32 bit or 128
    /// bit form that fits, the least significant byte first.
    var advertisingBytes: [UInt8] {
        if let short { return [UInt8(short & 0xff), UInt8(short >> 8)] }
        if let value = short32 { return (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(8 * $0)) } }
        return bytes16.reversed()
    }

    /// A UUID as ATT carries it (2 or 16 bytes, least significant first).
    init?(att bytes: some Collection<UInt8>) {
        switch bytes.count {
        case 2:
            let array = Array(bytes)
            self.init(short: UInt16(array[0]) | UInt16(array[1]) << 8)
        case 16:
            self.init(bytes16: Array(bytes.reversed()))
        default:
            return nil
        }
    }
}

/// How a radio names a peer: Core Bluetooth's peripheral identifier, 16
/// bytes. It never leaves the host; the guest sees an address derived from it
/// (`PeerAddress`).
public struct PeerKey: Hashable, Sendable {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) {
        var kept = Array(bytes.prefix(16))
        while kept.count < 16 { kept.append(0) }
        self.bytes = kept
    }
}

/// The number of one connect or one discovery the bridge asked of the radio.
/// The bridge gives each its own (a connect and a discovery draw from one
/// counter), the number rises through the run, is never used twice and is kept
/// across Reset, OPEN and CLOSED. The radio hands it back with every answer to
/// that operation, and the bridge ignores an answer whose number is not the live
/// one of its kind for the peer (counted as `radioStale`).
public struct RadioOperation: Hashable, Sendable {
    public let raw: UInt64

    public init(raw: UInt64) { self.raw = raw }
}

/// How a radio names a characteristic or a descriptor of one peer, for the
/// tree it last discovered: opaque to the bridge. A rediscovery gives new ones.
public struct AttributeID: Hashable, Sendable {
    public let raw: UInt32

    public init(raw: UInt32) { self.raw = raw }
}

/// The radio's state, as Core Bluetooth reports its manager. `unknown` is only
/// the state before the radio's first report (the bridge asks nothing of the
/// radio until it says `on`); Core Bluetooth's `resetting` is `off`.
public enum RadioPower: Equatable, Sendable {
    case unknown, on, off, unauthorized, unsupported
}

/// What a radio operation failed with, as the bridge needs to tell it apart
/// (the radio maps its own error domains onto these): an ATT error code, a
/// connection error, or anything else.
public enum RadioError: Error, Equatable, Sendable {
    /// The peer answered with an ATT error (`CBATTErrorDomain`: the code is the ATT code).
    case att(UInt8)
    /// The link timed out (`CBErrorConnectionTimeout`).
    case connectionTimeout
    /// The peer ended the link (`CBErrorPeripheralDisconnected`).
    case peripheralDisconnected
    /// The link could not be made (`CBErrorConnectionFailed`).
    case connectionFailed
    case other

    /// Whether the error means that the link is gone.
    var endsLink: Bool {
        switch self {
        case .connectionTimeout, .peripheralDisconnected, .connectionFailed: true
        case .att, .other: false
        }
    }

    /// The HCI disconnection reason of a link that ended with this error.
    var hciReason: UInt8 {
        switch self {
        case .peripheralDisconnected: 0x13
        case .connectionFailed: 0x3e
        case .connectionTimeout, .att, .other: 0x08
        }
    }
}

/// One advertisement the radio heard: what Core Bluetooth gives of it (its
/// eight advertisement data keys) with the peer's key and signal strength. The
/// bridge turns it into legacy advertising data (`Advertising`).
public struct Advertisement: Equatable, Sendable {
    public struct ServiceData: Equatable, Sendable {
        public var uuid: BluetoothUUID
        public var data: [UInt8]

        public init(uuid: BluetoothUUID, data: [UInt8]) {
            self.uuid = uuid
            self.data = data
        }
    }

    public var peer: PeerKey
    /// 127 when the radio did not say.
    public var rssi: Int8
    public var connectable: Bool
    public var localName: String?
    /// The company identifier and the data, as Core Bluetooth gives them.
    public var manufacturerData: [UInt8]?
    public var serviceData: [ServiceData]
    public var serviceUUIDs: [BluetoothUUID]
    public var overflowServiceUUIDs: [BluetoothUUID]
    public var solicitedServiceUUIDs: [BluetoothUUID]
    public var txPower: Int8?

    public init(
        peer: PeerKey, rssi: Int8 = 127, connectable: Bool = true, localName: String? = nil, manufacturerData: [UInt8]? = nil,
        serviceData: [ServiceData] = [], serviceUUIDs: [BluetoothUUID] = [], overflowServiceUUIDs: [BluetoothUUID] = [],
        solicitedServiceUUIDs: [BluetoothUUID] = [], txPower: Int8? = nil
    ) {
        self.peer = peer
        self.rssi = rssi
        self.connectable = connectable
        self.localName = localName
        self.manufacturerData = manufacturerData
        self.serviceData = serviceData
        self.serviceUUIDs = serviceUUIDs
        self.overflowServiceUUIDs = overflowServiceUUIDs
        self.solicitedServiceUUIDs = solicitedServiceUUIDs
        self.txPower = txPower
    }
}

/// What the radio discovered of a peer: services, with their included
/// services, characteristics and descriptors, in the radio's own order.
public struct AttributeTree: Equatable, Sendable {
    public struct Descriptor: Equatable, Sendable {
        public var id: AttributeID
        public var uuid: BluetoothUUID

        public init(id: AttributeID, uuid: BluetoothUUID) {
            self.id = id
            self.uuid = uuid
        }
    }

    public struct Characteristic: Equatable, Sendable {
        public var id: AttributeID
        public var uuid: BluetoothUUID
        /// The low byte of Core Bluetooth's `CBCharacteristicProperties`, which is the ATT properties byte.
        public var properties: UInt8
        public var descriptors: [Descriptor]

        public init(id: AttributeID, uuid: BluetoothUUID, properties: UInt8, descriptors: [Descriptor] = []) {
            self.id = id
            self.uuid = uuid
            self.properties = properties
            self.descriptors = descriptors
        }
    }

    public struct Service: Equatable, Sendable {
        public var uuid: BluetoothUUID
        public var primary: Bool
        /// Positions in `AttributeTree.services` of the services this one includes.
        public var includes: [Int]
        public var characteristics: [Characteristic]

        public init(uuid: BluetoothUUID, primary: Bool = true, includes: [Int] = [], characteristics: [Characteristic] = []) {
            self.uuid = uuid
            self.primary = primary
            self.includes = includes
            self.characteristics = characteristics
        }
    }

    /// The peripheral's name, which becomes the Device Name characteristic.
    public var peerName: String?
    public var services: [Service]

    public init(peerName: String? = nil, services: [Service] = []) {
        self.peerName = peerName
        self.services = services
    }

    /// What the bridge can use of the tree, copied out of a tree the radio made as large as it liked: the services
    /// the table takes (and the peer's own Generic Access and Generic Attribute, which it skips), each with the
    /// characteristics that fit its handles and the descriptors it keeps. Smaller trees are returned as they are.
    func bounded() -> AttributeTree {
        let serviceLimit = BluetoothLimits.tableServices + 2
        let characteristicLimit = BluetoothLimits.attributeHandles
        let descriptorLimit = BluetoothLimits.descriptorsPerCharacteristic
        let fits =
            services.count <= serviceLimit
            && services.allSatisfy { service in
                service.characteristics.count <= characteristicLimit
                    && service.characteristics.allSatisfy { $0.descriptors.count <= descriptorLimit }
            }
        if fits { return self }
        var copy = AttributeTree(peerName: peerName)
        for service in services.prefix(serviceLimit) {
            var kept = service
            kept.characteristics = service.characteristics.prefix(characteristicLimit).map { characteristic in
                var shortened = characteristic
                shortened.descriptors = Array(characteristic.descriptors.prefix(descriptorLimit))
                return shortened
            }
            copy.services.append(kept)
        }
        return copy
    }
}

/// What the bridge asks of the radio. Every call is on the controller's queue
/// and returns at once; the answer comes later, through `BluetoothRadioEvents`
/// (never from inside the call). The radio keeps one operation of a kind for a
/// peer at a time as far as the bridge asks it to: the bridge serves one guest
/// request at a time for each link.
///
/// A connect and a discovery each carry a `RadioOperation`, and what the radio
/// says of them carries it back. The radio's obligations, which the bridge
/// relies on (Core Bluetooth cannot tell two connects to one peripheral apart,
/// so the radio does):
/// - O1. Each answer names the operation it answers. A connect operation gets at
///   most one connect result and at most one disconnect, a discovery operation at
///   most one `radioDiscovered`. The radio names no operation it was not given,
///   and none again after its end.
/// - O2. At most one connect and at most one discovery chain is outstanding for a
///   peripheral at Core Bluetooth. A connect asked while a cancelled one has not
///   been seen to end is held until that one ends (`didFailToConnect` or
///   `didDisconnect` for the peripheral, or 2 seconds); a discovery asked while a
///   chain runs is held until the chain ends, and a chain is abandoned after 20
///   seconds and reported failed under its own operation. A disconnect ends the
///   chain in flight and reports it failed under its own operation.
/// - O3. A callback that cannot say which operation it answers goes to the
///   operation that is current for the peripheral and the kind: a `didConnect`
///   while a connect is held completes the held one (one connection serves
///   whoever wants the peripheral); a `didFailToConnect` or `didDisconnect`
///   during the hold ends the cancelled one, under its own number, and the held
///   one is then issued. A callback with no current operation is reported under
///   the most recently ended operation of its kind, which the bridge ignores; so
///   is a `didDisconnect` while the peripheral's state is connected.
/// - O4. The radio makes no connection the bridge did not ask for (no automatic
///   reconnection): it would have no operation.
/// - O5. The attribution of O2 and O3 is a pure type of this module, tested
///   without Core Bluetooth.
public protocol BluetoothRadio: AnyObject {
    /// Scans for every advertisement, or stops. `allowDuplicates` is false for
    /// a scan that only learns the keys of peers a connect wants.
    func setScanning(_ on: Bool, allowDuplicates: Bool)
    /// Connects to a peer under a new operation. The radio does not time a connect out.
    func connect(_ peer: PeerKey, _ operation: RadioOperation)
    /// Ends the connect `operation` if it has not completed. The radio ends the
    /// operation with its own `radioConnectFailed`; one that still comes under a
    /// number the bridge no longer holds is ignored.
    func cancelConnect(_ peer: PeerKey, _ operation: RadioOperation)
    /// Ends the link `operation` made (or a connect that completed after the bridge
    /// no longer wanted it); its end is told as `radioDisconnected` under that operation.
    func disconnect(_ peer: PeerKey, _ operation: RadioOperation)
    /// Discovers the services of a connected peer, with their included
    /// services, characteristics and descriptors, under a new operation.
    func discover(_ peer: PeerKey, _ operation: RadioOperation)
    /// Reads the value of a characteristic or a descriptor. The answer is
    /// `radioValue`, as is every notification.
    func read(_ peer: PeerKey, _ attribute: AttributeID)
    func write(_ peer: PeerKey, _ attribute: AttributeID, _ value: [UInt8], withResponse: Bool)
    /// Starts or stops notifications of a characteristic; the answer is `radioNotifyState`. After a rediscovery the
    /// bridge subscribes again by the new names, and ends by the old name a subscription whose characteristic did not
    /// come through: a radio that no longer holds that name answers it without error.
    func setNotify(_ peer: PeerKey, _ characteristic: AttributeID, _ on: Bool)
    func readRSSI(_ peer: PeerKey)
    /// Whether a write without response can be sent now; if not, the radio
    /// tells `radioReadyToWriteWithoutResponse` when it can.
    func canSendWriteWithoutResponse(_ peer: PeerKey) -> Bool
    /// The most the radio writes in one operation, with or without response.
    func maximumWriteLength(_ peer: PeerKey, withResponse: Bool) -> Int
}

/// What the radio tells the bridge. Every call is on the controller's queue.
/// `radioValue` merges the result of a read and a notification, as Core
/// Bluetooth does: a value for an attribute the bridge is reading answers the
/// read; any other value is a notification. The events about a connect or a
/// discovery name its operation; the others need none: an `AttributeID` belongs
/// to one discovery of one link and is never used twice in a run, a service
/// change costs at most one bounded rediscovery, a ready event is a level the
/// bridge checks against the live link, and the latest signal strength wins.
public protocol BluetoothRadioEvents: AnyObject {
    func radioPower(_ power: RadioPower)
    func radioAdvertisement(_ advertisement: Advertisement)
    func radioConnected(_ peer: PeerKey, _ operation: RadioOperation)
    func radioConnectFailed(_ peer: PeerKey, _ operation: RadioOperation, _ error: RadioError)
    /// A link ended, under the operation of the connect that made it; the error
    /// is nil when the bridge ended it.
    func radioDisconnected(_ peer: PeerKey, _ operation: RadioOperation, _ error: RadioError?)
    func radioDiscovered(_ peer: PeerKey, _ operation: RadioOperation, _ result: Result<AttributeTree, RadioError>)
    func radioServicesChanged(_ peer: PeerKey)
    func radioValue(_ peer: PeerKey, _ attribute: AttributeID, _ result: Result<[UInt8], RadioError>)
    func radioWrote(_ peer: PeerKey, _ attribute: AttributeID, _ error: RadioError?)
    func radioNotifyState(_ peer: PeerKey, _ characteristic: AttributeID, _ error: RadioError?)
    func radioReadyToWriteWithoutResponse(_ peer: PeerKey)
    func radioRSSI(_ peer: PeerKey, _ rssi: Int8)
}
