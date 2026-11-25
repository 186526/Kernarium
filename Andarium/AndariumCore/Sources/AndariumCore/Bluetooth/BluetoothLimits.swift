// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Every bound the Bluetooth controller applies to what the guest drives, in
/// one place. The guest is hostile (root included): each length, count and
/// table it can grow has a bound here, and the controller's tests exceed each
/// one. What happens beyond a bound is stated beside it: a frame that cannot be
/// trusted again closes the stream (`BluetoothViolation`), anything else is
/// dropped and counted, or answered with the status the specification names.
public enum BluetoothLimits {
    // MARK: The stream

    /// The hello that opens each direction: "KBLE", a version and flags.
    public static let helloBytes = 8
    /// The guest's hello must arrive this long after the stream opens.
    public static let helloTimeout: UInt64 = 5 * nanosecondsPerSecond
    /// A command's parameters: the encoding's own bound (a `uint8` length).
    public static let commandParameters = 255
    /// The data of one ACL packet from the guest: the LE buffer size the
    /// controller reports. A longer one closes the stream.
    public static let aclData = 251
    /// What an ACL frame adds to its data on the stream: the type, the handle
    /// and flags, and the length.
    public static let aclFrameHeader = 5
    /// The body of a control frame. A longer one closes the stream.
    public static let controlBody = 32
    /// How much of a stream is looked at at once; the reader keeps nothing
    /// beyond a frame that has not all arrived.
    public static let streamReadBuffer = 4096
    /// The most a frame the guest sends can occupy: the type byte, the header
    /// (a command's three bytes, an ACL packet's four, a control frame's two)
    /// and the data of the largest.
    public static let largestGuestFrame = max(1 + 3 + commandParameters, 1 + 4 + aclData, 1 + 2 + controlBody)

    // MARK: Credits and links

    /// The LE ACL packets the controller can hold for the guest at once: its
    /// buffer count, so the most the guest can have sent and not had returned.
    public static let leCredits = 16
    /// Packets the controller cannot take (an unknown handle outside the grace
    /// of `endedHandleGrace`, broadcast flags, over the credits) in any
    /// `packetViolationWindow` of one stream; one more closes the stream.
    public static let packetViolationsBeforeClose = 64
    public static let packetViolationWindow: UInt64 = 60 * nanosecondsPerSecond
    /// A handle that ended is remembered this long, and this many of them: the
    /// guest's packets for it, in flight when it ended, are a race, not a violation.
    public static let endedHandleGrace: UInt64 = 2 * nanosecondsPerSecond
    public static let recentlyEndedHandles = 16
    /// A stream that passed its hello and stayed up this long was a good one: the
    /// reconnect delay starts over.
    public static let streamStable: UInt64 = 60 * nanosecondsPerSecond
    /// Live links.
    public static let links = 4
    /// The largest connection handle (the specification's 0x0EFF).
    public static let largestHandle: UInt16 = 0x0EFF
    /// Credits of one handle are returned in one event within this time.
    public static let creditBatch: UInt64 = 10 * nanosecondsPerMillisecond

    // MARK: Lists and tables

    /// The filter accept list.
    public static let acceptList = 16
    /// Radio connects pending at once for one create-connection procedure; the
    /// most recently seen peers are asked first.
    public static let pendingConnects = 8
    /// Entries of the duplicate filter of one scan; the oldest is forgotten.
    public static let duplicateFilter = 256
    /// Addresses remembered with when they were last heard (any address, not
    /// only the accept list's), the least recently heard going first.
    public static let heardAddresses = 256
    /// A candidate of a create-connection procedure whose radio connect failed
    /// is asked again after these delays, and its failure after the last of them
    /// ends the procedure (so `connectRetryDelays.count + 1` failures).
    public static let connectRetryDelays: [UInt64] = [1 * nanosecondsPerSecond, 2 * nanosecondsPerSecond]
    /// Peers the guest disconnected that are remembered, for the hold-off.
    public static let disconnectedPeers = 16

    // MARK: Output to the guest

    /// Bytes waiting for the guest to read, in all. A frame that must be
    /// delivered and does not fit means the guest is not reading: the stream is
    /// closed.
    public static let outbound = 256 * 1024
    /// The layer's ACL data is refused (not a violation) when the PDU, whole as
    /// it goes on the stream, would take what waits for the guest above this much,
    /// and the layer is told when it falls to `outboundRoom`. Mandatory events
    /// then always have the rest of the output, which is the same much.
    public static let outboundForLayer = 128 * 1024
    /// The output falls to this much after a refusal: the layer may offer again.
    public static let outboundRoom = 64 * 1024
    /// Calls from the layer made while a layer call was on the stack, that are
    /// kept to run once the controller's own work has returned; more than this
    /// in one drain (those kept while it runs included) is a seam fault.
    public static let deferredLayerCalls = 64
    /// Advertising reports are dropped (counted) while this much is waiting.
    public static let outboundForReports = 64 * 1024

    // MARK: Rates

    /// Advertising reports passed to the guest for each peer in any second
    /// (a trailing window; Reset and open do not renew it).
    public static let reportsPerPeerPerSecond = 10
    /// Advertising reports passed to the guest in any second, in all.
    public static let reportsPerSecond = 100
    /// The radio's scan is started at most this many times a second.
    public static let scanStartsPerSecond = 2
    /// A peer the guest disconnected is not connected again for this long.
    public static let reconnectHoldOff: UInt64 = nanosecondsPerSecond
    /// An inquiry (which finds nothing) lasts its length, but never longer.
    public static let inquiryLimit: UInt64 = 15 * nanosecondsPerSecond
    /// Unknown opcodes kept by number in the counters (the rest are counted).
    public static let unknownOpcodesKept = 64
    /// A read of a link's signal strength reaches the radio at most this often.
    public static let rssiRead: UInt64 = nanosecondsPerSecond

    // MARK: Closing the stream

    /// Violation closes in one run after which the stream is not opened again.
    public static let violationClosesPerRun = 3
    /// The delays before connecting again, in seconds; the last repeats.
    public static let reconnectDelays: [Double] = [0.5, 1, 2, 4, 8]

    /// How long to wait before the connection attempt after `failures`
    /// attempts in a row that did not last.
    public static func reconnectDelay(afterFailures failures: Int) -> Double {
        reconnectDelays[min(max(failures, 1), reconnectDelays.count) - 1]
    }

    // MARK: Memory

    /// What the controller's own accounting may reach with every bound full.
    public static let memoryCeiling = 2 * 1024 * 1024

    public static let nanosecondsPerSecond: UInt64 = 1_000_000_000
    public static let nanosecondsPerMillisecond: UInt64 = 1_000_000
}

/// Why the controller ended a stream. Every close is one of these, recorded in
/// the counters; the reconnect that follows is the owner's.
public enum BluetoothViolation: String, CaseIterable, Sendable {
    /// The hello was not "KBLE", version 1, flags 0.
    case badHello
    /// No hello within `BluetoothLimits.helloTimeout`.
    case helloTimeout
    /// A frame type the guest does not send.
    case unknownFrameType
    /// A control kind the guest does not send.
    case unknownControl
    /// An ACL packet of more than `BluetoothLimits.aclData` bytes.
    case oversizedACL
    /// A control body of more than `BluetoothLimits.controlBody` bytes.
    case oversizedControl
    /// A command before the controller was ready (or after it was closed).
    case commandBeforeReady
    /// An ACL packet before the controller was ready.
    case aclBeforeReady
    /// More than `BluetoothLimits.packetViolationsBeforeClose` packets that
    /// the controller could not take.
    case packetFlood
    /// The guest is not reading what the controller must deliver.
    case outboundOverflow
    /// The layer below broke its contract (more than
    /// `BluetoothLimits.deferredLayerCalls` calls made from inside its own
    /// calls in one drain), or the run used every number an attempt can have.
    case seamFault
}

/// What happened in a run, as numbers and classes only: never an address, a
/// name, a key or a value (the bug report prints these).
public struct BluetoothCounters: Equatable, Sendable {
    public var streamOpens = 0
    /// Streams the owner closed (or lost), by violation, and those without one.
    public var violationCloses: [BluetoothViolation: Int] = [:]
    public var otherCloses = 0
    public var linksOpened = 0
    /// Links that ended because the guest disconnected them, the radio ended
    /// them, or the controller was reset or closed.
    public var linksEndedByGuest = 0
    public var linksEndedByRadio = 0
    public var linksEndedByReset = 0
    public var commandsAnswered = 0
    /// Commands shorter than their fixed parameters.
    public var commandsTooShort = 0
    /// Commands the controller does not handle, and the first of their opcodes
    /// (`BluetoothLimits.unknownOpcodesKept`), each once, in order of arrival.
    public var unknownCommands = 0
    public var unknownOpcodes: [UInt16] = []
    public var aclUnknownHandle = 0
    /// Packets with broadcast flags, or the reserved packet boundary.
    public var aclBadFlags = 0
    public var aclOverCredit = 0
    public var reportsDroppedByRate = 0
    public var reportsDroppedByOutput = 0
    public var framesDroppedByOutput = 0
    /// Calls of the layer below made from inside a call to it (the contract
    /// forbids it), and the data it offered that the controller refused.
    public var layerReentries = 0
    public var aclRefused = 0

    public var totalViolationCloses: Int { violationCloses.values.reduce(0, +) }

    public init() {}
}
