// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What an ACL packet of the guest became in the layer below the controller.
public enum HciACLDisposition: Sendable {
    /// The packet was taken (or dropped): its buffer is free, so the controller
    /// returns the credit.
    case consumed
    /// The packet waits for the radio. The credit is returned when the layer
    /// calls `HciLinkEvents.linkReleaseCredit`; the guest, out of credits,
    /// stops sending. That is the back-pressure of a write the radio cannot take.
    case held
}

/// One advertisement the radio heard, as the controller's report: the address
/// is the synthetic one the layer below derived, the data is what the layer
/// synthesised from the radio's advertisement (at most 31 bytes), and the scan
/// response is passed to an active scan only.
public struct HciAdvertisingReport: Equatable, Sendable {
    public var address: HciAddress
    public var connectable: Bool
    public var data: [UInt8]
    public var scanResponse: [UInt8]?
    /// 127 when the radio did not say.
    public var rssi: Int8

    public init(address: HciAddress, connectable: Bool, data: [UInt8], scanResponse: [UInt8]? = nil, rssi: Int8 = 127) {
        self.address = address
        self.connectable = connectable
        self.data = data
        self.scanResponse = scanResponse
        self.rssi = rssi
    }
}

/// What the controller asks of the layer below it: the radio, behind the
/// layers that turn its peers into addresses and its attributes into L2CAP and
/// ATT. Every call is on the controller's queue and returns at once; the answers
/// come back through `HciLinkEvents`, later.
public protocol HciLinkLayer: AnyObject {
    /// Scans, or stops scanning. The controller starts a scan at most twice a
    /// second, however fast the guest toggles.
    func setScanning(_ on: Bool)
    /// Connects to a peer. False when the layer does not know the peer (it has
    /// not heard it): the controller asks again when the peer is next heard.
    func connect(_ address: HciAddress) -> Bool
    func cancelConnect(_ address: HciAddress)
    /// Ends a link the guest disconnected. No event is wanted for it.
    func disconnect(handle: UInt16)
    /// An ACL packet of the guest on a live link, with its packet boundary flag
    /// (0 or 2 first, 1 continuing). The layer reassembles. It may answer
    /// `held` and call `linkReleaseCredit` only after this call returned.
    func sendACL(handle: UInt16, boundary: UInt8, data: [UInt8]) -> HciACLDisposition
    /// Asks for the link's signal strength, answered by `linkRSSI`.
    func readRSSI(handle: UInt16)
    /// Drops every link, connect and scan: the controller was reset or closed.
    func reset()
}

/// What the layer below tells the controller. Every call is on the
/// controller's queue.
public protocol HciLinkEvents: AnyObject {
    /// An advertisement was heard. The controller applies the guest's scan and
    /// filter settings, so the layer sends every one it hears, also when only
    /// a connect needs it.
    func linkAdvertisement(_ report: HciAdvertisingReport)
    /// A connect succeeded. The answer is the new link's handle, or nil when the
    /// controller wants no link (none was asked for, or the limit is reached): the
    /// layer then disconnects it and never reports it.
    func linkConnected(_ address: HciAddress) -> UInt16?
    func linkConnectFailed(_ address: HciAddress)
    /// A link ended, with the HCI reason (0x08 timeout, 0x13 remote user,
    /// 0x3e failed to be established, and so on).
    func linkDisconnected(handle: UInt16, reason: UInt8)
    /// An L2CAP PDU for the guest. The controller fragments it.
    func linkACL(handle: UInt16, pdu: [UInt8])
    /// The credit of a packet that `sendACL` answered `held`.
    func linkReleaseCredit(handle: UInt16)
    func linkRSSI(handle: UInt16, rssi: Int8)
}
