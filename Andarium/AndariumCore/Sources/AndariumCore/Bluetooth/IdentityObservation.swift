// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// What the application saw of an installation's identity files before the runtime's start prepared it, to tell after
/// the start whether the files hold what the start used.
///
/// The runtime keeps a valid identity when the data disk was there, and writes a new identity (and Bluetooth values
/// bound to it) when the disk is new or the file invalid. When it cannot write the new one it uses it all the same and
/// leaves the files as they were (`IdentityOutcome::unsaved` in `darwin/device/block/android_identity.cpp`), which
/// nothing the application can call says. So the files are the start's only when the data disk was there before (the
/// runtime then keeps what a valid file holds), or when the identity file is not the one that was there before (the
/// start wrote it).
public struct IdentityObservation: Equatable, Sendable {
    /// What a file was: where it is, how big, and when it last changed. A file the runtime replaces is another file.
    public struct Stamp: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
    }

    /// The data disk was there (the runtime creates a disk that is not, and a new disk takes a new identity).
    public var dataDiskExisted: Bool
    public var identity: Stamp?
    public var bluetooth: Stamp?

    public init(dataDiskExisted: Bool, identity: Stamp?, bluetooth: Stamp?) {
        self.dataDiskExisted = dataDiskExisted
        self.identity = identity
        self.bluetooth = bluetooth
    }

    /// The files as they are now, as the runtime names them beside the identity file; a name that is not there, or
    /// that cannot be looked at, has no stamp.
    public static func read(identityFile: URL) -> IdentityObservation {
        let directory = identityFile.deletingLastPathComponent()
        return IdentityObservation(
            dataDiskExisted: stamp(directory.appendingPathComponent(InstanceFiles.dataDisk)) != nil,
            identity: stamp(identityFile),
            bluetooth: stamp(directory.appendingPathComponent(InstanceFiles.bluetoothFile)))
    }

    private static func stamp(_ file: URL) -> Stamp? {
        var details = stat()
        guard lstat(file.path, &details) == 0 else { return nil }
        return Stamp(
            device: UInt64(bitPattern: Int64(details.st_dev)), inode: UInt64(details.st_ino), size: Int64(details.st_size),
            modifiedSeconds: Int64(details.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(details.st_mtimespec.tv_nsec),
            changedSeconds: Int64(details.st_ctimespec.tv_sec), changedNanoseconds: Int64(details.st_ctimespec.tv_nsec))
    }

    /// Whether the files `now` are what the start that began from `before` used.
    static func startUsedTheFiles(before: IdentityObservation, now: IdentityObservation) -> Bool {
        if before.dataDiskExisted { return true }
        // A new disk takes a new identity: the files are the start's only if the start wrote the identity file.
        guard let written = now.identity else { return false }
        return written != before.identity
    }
}
