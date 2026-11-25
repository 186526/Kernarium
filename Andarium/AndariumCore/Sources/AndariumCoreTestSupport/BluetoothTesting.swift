// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

// The Bluetooth stream from the guest's end, and a layer below the
// controller with no radio behind it: for the package's tests and the test-only
// `andarium-bluetooth-probe`, never for the application.

/// The host's frames out of a byte stream, as the guest's HAL reads them: the
/// hello first, then events, ACL data and control frames. A frame that breaks
/// the format (a type the host does not send, an oversized body) fails the read.
public struct BluetoothHostFrameReader {
    public struct Output {
        public var helloRead = false
        public var frames: [BluetoothHostFrame] = []
        public var failure: String?
    }

    private var buffer: [UInt8] = []
    public private(set) var helloReceived = false

    public init() {}

    public mutating func feed(_ bytes: some Collection<UInt8>) -> Output {
        var output = Output()
        buffer.append(contentsOf: bytes)
        var offset = 0
        defer { buffer.removeFirst(offset) }
        if !helloReceived {
            guard buffer.count >= BluetoothLimits.helloBytes else { return output }
            guard Array(buffer[0..<BluetoothLimits.helloBytes]) == BluetoothWire.hello else {
                output.failure = "bad hello"
                return output
            }
            helloReceived = true
            output.helloRead = true
            offset = BluetoothLimits.helloBytes
        }
        while buffer.count - offset >= 1 {
            let available = buffer.count - offset
            switch BluetoothWire.FrameType(rawValue: buffer[offset]) {
            case .event:
                guard available >= 3, available >= 3 + Int(buffer[offset + 2]) else { return output }
                let length = Int(buffer[offset + 2])
                output.frames.append(.event(code: buffer[offset + 1], parameters: Array(buffer[offset + 3..<offset + 3 + length])))
                offset += 3 + length
            case .acl:
                guard available >= 5 else { return output }
                let length = Int(buffer[offset + 3]) | Int(buffer[offset + 4]) << 8
                guard length <= BluetoothLimits.aclData else {
                    output.failure = "oversized ACL"
                    return output
                }
                guard available >= 5 + length else { return output }
                let handleAndFlags = UInt16(buffer[offset + 1]) | UInt16(buffer[offset + 2]) << 8
                output.frames.append(.acl(handleAndFlags: handleAndFlags, data: Array(buffer[offset + 5..<offset + 5 + length])))
                offset += 5 + length
            case .control:
                guard available >= 3 else { return output }
                let length = Int(buffer[offset + 2])
                guard length <= BluetoothLimits.controlBody, let kind = BluetoothWire.ControlKind(rawValue: buffer[offset + 1]) else {
                    output.failure = "bad control frame"
                    return output
                }
                guard available >= 3 + length else { return output }
                output.frames.append(.control(kind, body: Array(buffer[offset + 3..<offset + 3 + length])))
                offset += 3 + length
            case .command, nil:
                output.failure = "unknown frame type"
                return output
            }
        }
        return output
    }
}

/// A layer below the controller that records what the controller asks of it
/// and answers as scripted: it knows the peers it is told of, and the test
/// plays what the radio would say through `events`. With no peer it is the
/// radio of an empty room.
public final class ScriptedHciLink: HciLinkLayer {
    public enum Call: Equatable {
        case scanning(Bool)
        case connect(HciAddress, known: Bool)
        case cancelConnect(HciAddress)
        case disconnect(UInt16)
        case acl(handle: UInt16, boundary: UInt8, data: [UInt8])
        case readRSSI(UInt16)
        case reset
    }

    public weak var events: (any HciLinkEvents)?
    public var knownPeers: Set<HciAddress> = []
    /// What `sendACL` answers.
    public var aclDisposition: HciACLDisposition = .consumed
    public private(set) var calls: [Call] = []

    public init() {}

    public func clearCalls() { calls.removeAll() }

    public func setScanning(_ on: Bool) { calls.append(.scanning(on)) }

    public func connect(_ address: HciAddress) -> Bool {
        let known = knownPeers.contains(address)
        calls.append(.connect(address, known: known))
        return known
    }

    public func cancelConnect(_ address: HciAddress) { calls.append(.cancelConnect(address)) }
    public func disconnect(handle: UInt16) { calls.append(.disconnect(handle)) }

    public func sendACL(handle: UInt16, boundary: UInt8, data: [UInt8]) -> HciACLDisposition {
        calls.append(.acl(handle: handle, boundary: boundary, data: data))
        return aclDisposition
    }

    public func readRSSI(handle: UInt16) { calls.append(.readRSSI(handle)) }
    public func reset() { calls.append(.reset) }
}
