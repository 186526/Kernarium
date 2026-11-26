// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The Bluetooth address and salt a run's controller has: the installation's own, which the runtime keeps beside the
/// identity file (`InstanceFiles.bluetoothFile`, `darwin/device/block/README.md`), or values made for this run alone.
///
/// The file's values are used only when every rule of the runtime's own reader holds (`RuntimeIdentityFiles`, which
/// follows `readIdentityFile` and `readBluetoothFile`): both files are regular files of at most 4096 bytes in the
/// runtime's flat-object grammar, the identity file has exactly `schema` (the number 1), `serialno` and `ethernet_mac`,
/// the Bluetooth file has exactly `schema` (the number 1), `serialno`, `bluetooth_address` and `bluetooth_salt`, no
/// member twice, its `serialno` is the identity file's, the address is six octets that are locally administered and
/// unicast and not `02:00:00:00:00:00`, and the salt is 64 hexadecimal digits, not all zero. A start that could not take
/// the installation's lock (`identity.lock` beside the identity file is no regular file) took values it did not save:
/// the files are then not the start's. Otherwise (no file, a damaged or foreign one, a start whose identity was not
/// saved, a run that stated identity values the application cannot read) the run's values are made from the system's
/// random bytes. They live in memory for the run only: they are never written, logged or sent, and the run's
/// `GuestIdentifiers` carries them so the start log's masks take them out.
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
        let sibling = identityFile.deletingLastPathComponent().appendingPathComponent(InstanceFiles.bluetoothFile)
        guard RuntimeIdentityFiles.lockUsable(besideIdentity: identityFile),
            let identity = BoundedFile.readRegular(identityFile, limit: limit), identity.count <= limit,
            let serial = RuntimeIdentityFiles.identitySerial(identity),
            let bluetooth = BoundedFile.readRegular(sibling, limit: limit), bluetooth.count <= limit,
            let values = RuntimeIdentityFiles.bluetoothValues(bluetooth, serial: serial)
        else { return nil }
        return ControllerIdentity(address: HciAddress(type: 0, bytes: values.address.reversed()), salt: values.salt, fromFile: true)
    }
}
