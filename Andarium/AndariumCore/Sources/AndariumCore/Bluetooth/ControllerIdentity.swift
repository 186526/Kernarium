// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The Bluetooth address and salt a run's controller has: the installation's own, which the runtime keeps beside the
/// identity file (`InstanceFiles.bluetoothFile`, `darwin/device/block/README.md`), or values made for this run alone.
///
/// The file's values are used only when every rule of the runtime's own reader holds (`readBluetoothFile`): both files
/// are regular files of at most 4096 bytes, the Bluetooth file has exactly `schema` (the number 1), `serialno`,
/// `bluetooth_address` and `bluetooth_salt`, its `serialno` is the identity file's, the address is six octets that are
/// locally administered and unicast and not `02:00:00:00:00:00`, and the salt is 64 hexadecimal digits, not all zero.
/// Otherwise (no file, a damaged or foreign one, a start whose identity was not saved, a run that stated identity
/// values the application cannot read) the run's values are made from the system's random bytes. They live in memory
/// for the run only: they are never written, logged or sent, and the run's `GuestIdentifiers` carries them so the
/// start log's masks take them out.
public struct ControllerIdentity: Equatable, Sendable {
    /// The controller's own address, public type.
    public let address: HciAddress
    /// 32 bytes the peers' addresses derive from.
    public let salt: [UInt8]
    /// Whether the values are the installation's (from the file) and not this run's.
    public let fromFile: Bool

    public init(address: HciAddress, salt: [UInt8], fromFile: Bool) {
        self.address = HciAddress(type: 0, bytes: address.bytes)
        self.salt = salt
        self.fromFile = fromFile
    }

    /// The six octets in the order of the text form (the most significant first), for masking.
    public var addressOctets: [UInt8] { address.bytes.reversed() }

    /// The salt as the Bluetooth file spells it: 64 lowercase hexadecimal digits.
    public var saltText: String { salt.map { String(format: "%02x", $0) }.joined() }

    /// Values for this run alone.
    public static func runOnly(random: (Int) -> [UInt8] = HciController.systemRandom) -> ControllerIdentity {
        var salt = random(32)
        while salt.count < 32 { salt.append(0x5a) }
        // A salt of zeros is no salt (the runtime refuses it too).
        if salt.allSatisfy({ $0 == 0 }) { salt[0] = 1 }
        return ControllerIdentity(address: HciAddress.randomLocal(using: random), salt: Array(salt.prefix(32)), fromFile: false)
    }

    /// The installation's values, or nil unless every rule above holds.
    public static func reading(identityFile: URL) -> ControllerIdentity? {
        let limit = GuestIdentifiers.identityFileLimit
        guard let identity = members(of: identityFile, limit: limit),
            let serial = identity["serialno"] as? String, isSerial(serial),
            let bluetooth = members(
                of: identityFile.deletingLastPathComponent().appendingPathComponent(InstanceFiles.bluetoothFile), limit: limit),
            bluetooth.count == 4,
            let schema = bluetooth["schema"] as? NSNumber, !isBoolean(schema), schema.doubleValue == 1,
            let owner = bluetooth["serialno"] as? String, owner == serial,
            let text = bluetooth["bluetooth_address"] as? String, let octets = octets(text),
            (octets[0] & 0x03) == 0x02, octets != [0x02, 0, 0, 0, 0, 0],
            let saltText = bluetooth["bluetooth_salt"] as? String, let salt = saltBytes(saltText), salt.contains(where: { $0 != 0 })
        else { return nil }
        return ControllerIdentity(address: HciAddress(type: 0, bytes: octets.reversed()), salt: salt, fromFile: true)
    }

    // MARK: The runtime's own grammar

    private static func members(of file: URL, limit: Int) -> [String: Any]? {
        guard let data = BoundedFile.readRegular(file, limit: limit), data.count <= limit else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// The runtime's `validSerial`: 6 to 20 letters and digits.
    private static func isSerial(_ text: String) -> Bool {
        (6...20).contains(text.utf8.count) && text.utf8.allSatisfy { isLetterOrDigit($0) }
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    /// `aa:bb:cc:dd:ee:ff`, of either case and nothing else.
    private static func octets(_ text: String) -> [UInt8]? {
        let bytes = Array(text.utf8)
        guard bytes.count == 17 else { return nil }
        var octets: [UInt8] = []
        for index in 0..<6 {
            let offset = index * 3
            if index != 0, bytes[offset - 1] != 0x3a { return nil }
            guard let high = hexValue(bytes[offset]), let low = hexValue(bytes[offset + 1]) else { return nil }
            octets.append(high << 4 | low)
        }
        return octets
    }

    /// 64 hexadecimal digits of either case.
    private static func saltBytes(_ text: String) -> [UInt8]? {
        let bytes = Array(text.utf8)
        guard bytes.count == 64 else { return nil }
        var salt: [UInt8] = []
        for index in 0..<32 {
            guard let high = hexValue(bytes[2 * index]), let low = hexValue(bytes[2 * index + 1]) else { return nil }
            salt.append(high << 4 | low)
        }
        return salt
    }
}
