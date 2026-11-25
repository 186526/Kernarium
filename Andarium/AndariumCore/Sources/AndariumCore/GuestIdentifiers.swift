// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The values the application knows of this installation that tell it from
/// another, so that a text the guest printed (the start log) can have them
/// taken out wherever they stand, and not only where a rule knows the format
/// they come in. They are never stored or sent: they are read as the text is
/// made.
public struct GuestIdentifiers: Equatable, Sendable {
    /// The serial number the guest reads as `ro.serialno`.
    public var serial: String?
    /// The host's adb public key as the kernel's command line carries it,
    /// base64 without a comment.
    public var adbKey: String?
    /// The hardware addresses the installation has, as their six bytes: eth0's
    /// and the Bluetooth controller's (the guest has only the first).
    public var hardwareAddresses: [[UInt8]]
    /// The names of the time zone the guest was given: the one it booted with,
    /// and the one the host is in now.
    public var timeZones: [String]
    /// The salt the Bluetooth controller derives its peers' addresses from, as
    /// the Bluetooth file spells it. It is the host's alone: the guest never has
    /// it, so no text of the guest's should; it is here only to be taken out of
    /// a text wherever it stands.
    public var bluetoothSalt: String?

    public static let none = GuestIdentifiers()

    public init(
        serial: String? = nil, adbKey: String? = nil, hardwareAddresses: [[UInt8]] = [], timeZones: [String] = [],
        bluetoothSalt: String? = nil
    ) {
        self.serial = serial
        self.adbKey = adbKey
        self.hardwareAddresses = hardwareAddresses
        self.timeZones = timeZones
        self.bluetoothSalt = bluetoothSalt
    }

    /// The most of either identity file that is read; the runtime's own limit
    /// (`darwin/device/block/README.md`).
    static let identityFileLimit = 4096

    /// The installation's serial number and eth0 address, from the file the
    /// runtime keeps beside the data disk (`InstanceFiles.identity`), and its
    /// Bluetooth address and salt, from the file beside that one
    /// (`InstanceFiles.bluetoothFile`), with the key and the zones the
    /// application stated at the start. A file that is absent, too long, not an
    /// object or without a value adds nothing, and either file is read without
    /// the other. A value is taken out of a text whatever installation the
    /// Bluetooth file says it was made for.
    public static func reading(identityFile: URL, adbKey: String?, timeZones: [String]) -> GuestIdentifiers {
        var identifiers = GuestIdentifiers(adbKey: adbKey, timeZones: timeZones)
        let identity = members(of: identityFile)
        if let serial = identity?["serialno"] as? String, (4...32).contains(serial.utf8.count) {
            identifiers.serial = serial
        }
        let bluetooth = members(
            of: identityFile.deletingLastPathComponent().appendingPathComponent(InstanceFiles.bluetoothFile))
        identifiers.hardwareAddresses = [identity?["ethernet_mac"], bluetooth?["bluetooth_address"]].compactMap {
            ($0 as? String).flatMap(hardwareAddress(_:))
        }
        if let salt = bluetooth?["bluetooth_salt"] as? String, isBluetoothSalt(salt) {
            identifiers.bluetoothSalt = salt
        }
        return identifiers
    }

    /// The object a file the runtime keeps holds, or nil for a file that is
    /// absent, too long or not an object, and for a name that is not a regular
    /// file (a link, a pipe, a directory): the feedback sheet reads these on
    /// the main actor, and a pipe with no writer would hold it.
    private static func members(of file: URL) -> [String: Any]? {
        guard let data = BoundedFile.readRegular(file, limit: identityFileLimit), data.count <= identityFileLimit else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Whether `text` is a salt as the Bluetooth file spells it: 64 hexadecimal
    /// digits of either case, which are not all zero.
    static func isBluetoothSalt(_ text: String) -> Bool {
        func isDigit(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) || (0x41...0x46).contains(byte)
        }
        return text.utf8.count == 64 && text.utf8.allSatisfy(isDigit) && text.utf8.contains { $0 != 0x30 }
    }

    /// The six bytes of `aa:bb:cc:dd:ee:ff` in either case; nil for any other text.
    public static func hardwareAddress(_ text: String) -> [UInt8]? {
        let octets = text.split(separator: ":", omittingEmptySubsequences: false)
        guard octets.count == 6 else { return nil }
        let bytes = octets.compactMap { $0.count == 2 ? UInt8($0, radix: 16) : nil }
        return bytes.count == 6 ? bytes : nil
    }
}
