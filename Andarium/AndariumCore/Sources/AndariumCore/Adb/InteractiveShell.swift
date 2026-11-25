// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the peer of an interactive shell did that the host does not take.
public enum AdbShellLimit: Error, Equatable, Sendable {
    /// More standard error than `AdbInteractiveShell.stderrLimit`.
    case standardError
    /// More messages that carry no media than the budget allows.
    case transport
}

/// A shell command on adb's shell protocol v2 that is read and written while
/// it runs: its standard output comes out of `readStdout`, and bytes for its
/// standard input go in through `writeStdin` from any thread. `AdbStream`
/// serves a caller that writes and then reads; this one serves a stream that
/// stays open, which a reader thread owns and a writer feeds.
///
/// One thread calls `readStdout` (it also answers the peer's data and the
/// acknowledgements of the writes). Any thread calls `writeStdin`; the writes
/// go one at a time, each waiting for the peer to take the one before it, as
/// adb's flow control asks. Every message the shell sends is behind one lock,
/// so a write cannot cut an acknowledgement in two on the transport.
///
/// What the peer says is bounded: standard error is counted and dropped (at
/// most `stderrLimit` bytes in all), and no packet is larger than a message.
public final class AdbInteractiveShell: @unchecked Sendable {
    public static let stderrLimit = 64 * 1024
    /// What the reader takes of traffic that carries no media: a burst of 128
    /// messages, and 8 a second on average (real time). The tool and adbd send
    /// next to none, so a peer that sends more is ending its own stream.
    static let transportBudget = FloodBucket(capacity: 128, perSecond: 8)
    /// ... and at most this many in all between two outputs of the tool, however
    /// slowly they come.
    static let unproductiveLimit = 2048
    /// How long one message may take to go out, in real time: a message is
    /// a few bytes, and a peer that has not taken it by then has stopped
    /// reading.
    public static let sendWait = Duration.seconds(5)

    private let connection: AdbConnection
    private let localID: UInt32
    private let remoteID: UInt32
    private let sendLock = NSLock()
    private let sendWait: Duration
    private let clock: @Sendable () -> Double
    /// Guards `awaitingOkay` and `ended`; the writer waits on it.
    private let flow = NSCondition()
    private var awaitingOkay = false
    private var ended = false
    // The reader thread's own.
    private var transport = AdbInteractiveShell.transportBudget
    private var unproductive = 0
    private var decoder = ShellV2Decoder()
    private var queued: [Data] = []
    private var stderrSeen = 0
    private var exit: Int?

    /// Opens `command` as a shell stream with the v2 protocol. The connection
    /// must not carry another stream while this one lives.
    public init(
        connection: AdbConnection, command: String, sendWait: Duration = AdbInteractiveShell.sendWait,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) throws {
        let stream = try connection.open(AdbConnection.shellService(command))
        self.connection = connection
        self.sendWait = sendWait
        self.clock = clock
        localID = stream.localID
        remoteID = stream.remoteID
    }

    /// The command's exit status, once its stream has said it.
    public var exitStatus: Int? { flow.withLock { exit } }

    // MARK: Reading

    /// The next standard output of the command, or nil when the stream has
    /// ended. Blocks. Call it from one thread.
    public func readStdout() throws -> Data? {
        while true {
            if !queued.isEmpty { return queued.removeFirst() }
            if flow.withLock({ ended }) { return nil }
            let message = try connection.receive()
            // Everything below that is not media is charged to the budget of
            // `AdbInteractiveShell.transportBudget`: the loop has no other limit,
            // since the tool may be silent for as long as nothing plays.
            guard message.arg1 == localID else {
                try charge()
                continue
            }
            switch message.command {
            case AdbWire.write:
                try send(AdbMessage(command: AdbWire.okay, arg0: localID, arg1: remoteID))
                let packets = try decoder.feed(message.payload)
                if packets.isEmpty { try charge() }
                for packet in packets {
                    switch packet.id {
                    case ShellPacket.stdout:
                        if packet.data.isEmpty {
                            try charge()
                        } else {
                            queued.append(packet.data)
                            unproductive = 0
                        }
                    case ShellPacket.stderr:
                        try charge()
                        stderrSeen += packet.data.count
                        if stderrSeen > Self.stderrLimit {
                            throw AdbShellLimit.standardError
                        }
                    case ShellPacket.exit:
                        let status = packet.data.first.map(Int.init)
                        flow.withLock { exit = status }
                        try charge()
                    default:
                        try charge()
                    }
                }
            case AdbWire.okay:
                // The acknowledgement of a write is the one an awaiting writer expects.
                let awaited = flow.withLock { () -> Bool in
                    defer {
                        awaitingOkay = false
                        flow.broadcast()
                    }
                    return awaitingOkay
                }
                if !awaited { try charge() }
            case AdbWire.close:
                flow.withLock {
                    ended = true
                    flow.broadcast()
                }
                // Answer the close; the peer may already be gone.
                try? send(AdbMessage(command: AdbWire.close, arg0: localID, arg1: remoteID))
            default:
                try charge()
            }
        }
    }

    /// One message of the kind that carries no media: empty and unknown
    /// packets, an acknowledgement nobody awaits, a message of another stream,
    /// a command adbd has no reason to send.
    private func charge() throws {
        // Over the rate, or too many in all since the last output of the tool.
        unproductive += 1
        guard transport.take(1, at: clock()), unproductive <= Self.unproductiveLimit else {
            throw AdbShellLimit.transport
        }
    }

    // MARK: Writing

    /// Sends `data` to the command's standard input, once the peer has taken
    /// the write before it. Throws `AdbError.timedOut` when it has not within
    /// `wait` of real time, and `streamClosed` when the stream ended.
    public func writeStdin(_ data: Data, wait: Duration) throws {
        let components = wait.components
        let deadline = Date(timeIntervalSinceNow: Double(components.seconds) + Double(components.attoseconds) / 1e18)
        var offset = data.startIndex
        repeat {
            let end = min(offset + ShellV2Decoder.maxPacket - 5, data.endIndex)
            let encoded = ShellPacket(id: ShellPacket.stdin, data: data[offset..<end]).encoded()
            // The shell packets are a byte stream over the WRTE messages, which
            // adbd reads across their edges: a message holds at most what the
            // connection negotiated, whatever the packet's size.
            var sent = encoded.startIndex
            while sent < encoded.endIndex {
                let stop = min(sent + connection.maxData, encoded.endIndex)
                try flow.withLock {
                    while awaitingOkay, !ended {
                        guard flow.wait(until: deadline) else { throw AdbError.timedOut }
                    }
                    if ended { throw AdbError.streamClosed }
                    awaitingOkay = true
                }
                try send(AdbMessage(command: AdbWire.write, arg0: localID, arg1: remoteID, payload: encoded[sent..<stop]))
                sent = stop
            }
            offset = end
        } while offset < data.endIndex
    }

    // MARK: Ending

    /// Ends the stream politely, from the reader's thread when it is done.
    public func close() {
        let wasEnded = flow.withLock { () -> Bool in
            defer {
                ended = true
                flow.broadcast()
            }
            return ended
        }
        if !wasEnded { try? send(AdbMessage(command: AdbWire.close, arg0: localID, arg1: remoteID)) }
    }

    /// Ends the connection from any thread, which wakes a `readStdout` blocked
    /// on it.
    public func abort() {
        flow.withLock {
            ended = true
            flow.broadcast()
        }
        connection.transport.shutdown()
    }

    /// Sends one message within `sendWait`, the wait for the lock included: a
    /// peer that has stopped reading holds the socket's write, and the deadline
    /// ends the connection, which wakes it and every send behind it.
    private func send(_ message: AdbMessage) throws {
        let deadline = SendDeadline(after: sendWait) { [weak self] in self?.abort() }
        defer { deadline.cancel() }
        do {
            try sendLock.withLock { try connection.send(message) }
        } catch {
            if deadline.fired { throw AdbError.timedOut }
            throw error
        }
    }
}

/// Calls `onFire` once, `wait` of real time from now, unless it is cancelled
/// first. The deadline of a send is what ends a stream whose peer stopped
/// reading, so it runs on a thread of its own and never waits for a dispatch
/// queue, whose pool a host busy with blocking work can hold for a long time.
private final class SendDeadline: @unchecked Sendable {
    private let key: UInt64
    private let didFire = Flag()

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    init(after wait: Duration, onFire: @escaping @Sendable () -> Void) {
        let components = wait.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let fired = didFire
        key = SendDeadlineMonitor.shared.add(after: seconds) {
            fired.set()
            onFire()
        }
    }

    var fired: Bool { didFire.isSet }
    func cancel() { SendDeadlineMonitor.shared.remove(key) }
}

/// The one thread that serves every send deadline. A deadline's work is the
/// abort of a connection, which does not block.
private final class SendDeadlineMonitor: @unchecked Sendable {
    static let shared = SendDeadlineMonitor()

    private let condition = NSCondition()
    private var entries: [UInt64: (due: Date, work: @Sendable () -> Void)] = [:]
    private var nextKey: UInt64 = 0
    private var running = false

    func add(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        nextKey += 1
        entries[nextKey] = (Date(timeIntervalSinceNow: max(seconds, 0)), work)
        if !running {
            running = true
            let thread = Thread { [self] in serve() }
            thread.name = "andarium.adb.send-deadlines"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        condition.signal()
        return nextKey
    }

    func remove(_ key: UInt64) {
        condition.lock()
        entries.removeValue(forKey: key)
        condition.unlock()
    }

    private func serve() {
        condition.lock()
        while true {
            let now = Date()
            if let due = entries.filter({ $0.value.due <= now }).min(by: { $0.value.due < $1.value.due }) {
                entries.removeValue(forKey: due.key)
                condition.unlock()
                due.value.work()
                condition.lock()
            } else if let next = entries.values.map(\.due).min() {
                _ = condition.wait(until: next)
            } else {
                condition.wait()
            }
        }
    }
}

/// A `MediaBridgePipe` over an interactive shell: the tool's standard output
/// and input, with the session's watchdog limiting how long a read waits.
public final class AdbShellPipe: MediaBridgePipe, @unchecked Sendable {
    /// How long a write waits for the tool to take the one before it, in real
    /// time: the tool answers a command in milliseconds.
    public static let writeWait = Duration.seconds(5)

    private let shell: AdbInteractiveShell
    private let watchdog: AdbWatchdog?

    public init(shell: AdbInteractiveShell, watchdog: AdbWatchdog?) {
        self.shell = shell
        self.watchdog = watchdog
    }

    public func read(limit: Duration?) throws -> Data? {
        if let limit { watchdog?.arm(idle: limit) } else { watchdog?.disarm() }
        defer { watchdog?.disarm() }
        do {
            return try shell.readStdout()
        } catch let limit as AdbShellLimit {
            // What the peer did that the host does not take is a violation of
            // the stream, whatever the session makes of the connection.
            switch limit {
            case .standardError: throw MediaBridgeViolation.flood(.standardError)
            case .transport: throw MediaBridgeViolation.flood(.transport)
            }
        } catch {
            // The watchdog ended the connection at the limit.
            if limit != nil, watchdog?.currentCause == .timedOut { throw MediaBridgePipeError.timedOut }
            throw error
        }
    }

    public func write(_ data: Data) throws {
        try shell.writeStdin(data, wait: Self.writeWait)
    }

    public func close() {
        shell.abort()
    }
}

/// Starts the tool over adb: one session of its own, which connects, starts
/// `kernarium_media serve`, and lives as long as the stream.
public struct AdbMediaBridgeLink: MediaBridgeLink {
    private let connector: any AdbConnector
    private let signer: (any AdbSigner)?
    private let clock: GuestRunClock

    public init(connector: any AdbConnector, signer: (any AdbSigner)?, clock: GuestRunClock) {
        self.connector = connector
        self.signer = signer
        self.clock = clock
    }

    public func makeAttempt() -> any MediaBridgeAttempt {
        AdbMediaBridgeAttempt(session: AdbSession(connector: connector, signer: signer, clock: clock))
    }
}

final class AdbMediaBridgeAttempt: MediaBridgeAttempt, @unchecked Sendable {
    private let session: AdbSession

    init(session: AdbSession) {
        self.session = session
    }

    func run(version: Int, helloWithin: Double, _ body: (any MediaBridgePipe) throws -> Void) throws {
        // A violation the body found is the stream's verdict. The session turns
        // every error of a connection its watchdog ended into a plain timeout
        // (a stall the client found is one), so the verdict is kept here and
        // thrown again, whatever the session made of it.
        let verdict = Verdict()
        let began = session.clock.seconds
        do {
            try session.run { connection in
                // Opening the shell is part of the time HELLO is owed in: the
                // watchdog ends a request that adbd never answers.
                let left = helloWithin - (session.clock.seconds - began)
                guard left > 0 else {
                    verdict.set(.stalled)
                    throw MediaBridgeViolation.stalled
                }
                session.watchdog.arm(idle: nil, overall: .milliseconds(Int64((left * 1000).rounded(.up))))
                let shell: AdbInteractiveShell
                do {
                    shell = try AdbInteractiveShell(
                        connection: connection, command: MediaBridgeProtocol.startCommand(version: version))
                } catch {
                    if session.watchdog.currentCause == .timedOut { verdict.set(.stalled) }
                    throw error
                }
                session.watchdog.disarm()
                defer { shell.close() }
                do {
                    try body(AdbShellPipe(shell: shell, watchdog: session.watchdog))
                } catch let violation as MediaBridgeViolation {
                    verdict.set(violation)
                    throw violation
                }
            }
        } catch {
            if let violation = verdict.violation { throw violation }
            throw error
        }
    }

    private final class Verdict: @unchecked Sendable {
        private let lock = NSLock()
        private var found: MediaBridgeViolation?
        var violation: MediaBridgeViolation? { lock.withLock { found } }
        func set(_ violation: MediaBridgeViolation) { lock.withLock { found = found ?? violation } }
    }

    func cancel() {
        session.cancel()
    }
}
