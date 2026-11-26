// SPDX-License-Identifier: GPL-2.0-or-later

#if ANDARIUM_BLUETOOTH

import AndariumCore
import Foundation
import os

/// Where the session's lines go: the system log and the process's standard error. They carry counters, opcode numbers
/// and violation classes, never an address, a key, a name, a UUID, a value or advertising bytes.
nonisolated enum BluetoothLog {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Andarium", category: "bluetooth")

    static func write(_ line: String) {
        logger.notice("\(line, privacy: .public)")
        fputs(line + "\n", stderr)
    }
}

/// The Bluetooth of one run on the device: whether the run asked for it, the controller's identity, the session that
/// owns the radio and the guest's stream, and the latest snapshot the session pushed. `LiveRuntime` calls it where it
/// calls the other host features; nothing here exists in a build without `ANDARIUM_BLUETOOTH`.
final class BluetoothRun {
    private let queue = DispatchQueue(label: "com.imxieyi.andarium.bluetooth")
    private let identityFile: () -> URL
    private var session: BluetoothSession?
    private var identity: ControllerIdentity?
    private var snapshot: BluetoothSessionSnapshot?
    /// Whether this run asked the runtime for the Bluetooth host feature: fixed at the start.
    private(set) var requested = false

    /// `identityFile` is where the runtime keeps the installation's identity, whose sibling holds its Bluetooth address
    /// and salt.
    init(identityFile: @escaping () -> URL) {
        self.identityFile = identityFile
    }

    /// The run begins: does it ask for Bluetooth. True only when the person's switch is on, iOS allows it, the Android
    /// release offers it, and the device is not the Simulator.
    func begin(switchOn: Bool, releaseOffers: Bool) -> Bool {
        endSession()
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        requested = BluetoothStart.requested(
            switchOn: switchOn, authorization: RadioMapping.currentAuthorization, releaseOffers: releaseOffers,
            compiledIn: true, simulator: simulator)
        identity = nil
        snapshot = nil
        return requested
    }

    /// The runtime has prepared the installation (the guest's display exists): the identity is read once, and the
    /// session is made.
    func runStarted() {
        guard requested, session == nil else { return }
        let identity = ControllerIdentity.reading(identityFile: identityFile()) ?? ControllerIdentity.runOnly()
        self.identity = identity
        let queue = self.queue
        session = BluetoothSession(
            opener: BluetoothConnector(), identity: identity, queue: queue, log: { BluetoothLog.write($0) },
            makeRadio: { CoreBluetoothRadio(queue: queue, clock: BluetoothSession.monotonicNanoseconds) },
            snapshots: { [weak self] snapshot in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.snapshot = snapshot } }
            })
    }

    func update(running: Bool, booted: Bool, foreground: Bool) {
        session?.update(enabled: requested, running: running, booted: booted, foreground: foreground)
    }

    func guestRestarted() {
        session?.guestRestarted()
    }

    /// The run is over: the session releases the radio and the stream, and is let go.
    func end() {
        endSession()
        requested = false
    }

    private func endSession() {
        session?.update(enabled: requested, running: false, booted: false, foreground: false)
        session = nil
    }

    /// The controller's address and salt, which a text the guest printed must not carry: the installation's, or the
    /// run's own.
    func add(to identifiers: inout GuestIdentifiers) {
        guard let identity else { return }
        identifiers.add(controllerAddress: identity.addressOctets, salt: identity.saltText)
    }

    func reportEntry(switchOn: Bool, releaseOffers: Bool) -> BugReportArchive.Entry {
        BluetoothReport.entry(
            .init(
                switchOn: switchOn, authorization: RadioMapping.currentAuthorization, releaseOffers: releaseOffers,
                requested: requested, session: snapshot))
    }
}

#endif
