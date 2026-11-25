// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCoreTestSupport
import Foundation
import Testing

@testable import AndariumCore

/// The interactive shell stream and the client over a scripted adbd: the tool
/// is a service that talks shell protocol v2 on a stream that stays open.
@Suite(.timeLimit(.minutes(1)))
struct MediaBridgeAdbTests {
    private static let service = "shell,v2,raw:kernarium_media serve 1"

    private func stdout(_ data: Data) -> Data { ShellPacket(id: ShellPacket.stdout, data: data).encoded() }

    private func connect(_ adbd: FakeAdbd) throws -> AdbConnection {
        let connection = AdbConnection(transport: adbd.client)
        try connection.handshake(signer: nil)
        return connection
    }

    /// What the tool does with a command: reads its input, as shell packets,
    /// and gives each complete frame to `handle`.
    private static func read(_ stream: FakeStream, into frames: @escaping (Data) throws -> Void) throws {
        var decoder = ShellV2Decoder()
        var held = Data()
        while let chunk = try stream.receive() {
            for packet in try decoder.feed(chunk) where packet.id == ShellPacket.stdin {
                held.append(packet.data)
                while held.count >= 8 {
                    let length = Int(held.littleEndian32(at: 4))
                    guard held.count >= 8 + length else { break }
                    try frames(Data(held.prefix(8 + length)))
                    held = Data(held.dropFirst(8 + length))
                }
            }
        }
    }

    @Test func itReadsTheStandardOutputAndWritesTheStandardInputAndSeesTheExit() throws {
        let received = FrameBox()
        let adbd = FakeAdbd(services: [Self.service: { stream in
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: MediaBridgeGuestFrames.hello()).encoded())
            try Self.read(stream) { frame in
                received.add(frame)
                try stream.send(ShellPacket(id: ShellPacket.stdout, data: MediaBridgeGuestFrames.result(id: 1, status: 0)).encoded())
                try stream.send(ShellPacket(id: ShellPacket.stderr, data: Data("kernarium_media: bye\n".utf8)).encoded())
                try stream.send(ShellPacket(id: ShellPacket.exit, data: Data([0])).encoded())
                try stream.close()
            }
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        #expect(try shell.readStdout() == MediaBridgeGuestFrames.hello())
        let command = try #require(MediaBridgeEncoder.frame(for: MediaBridgeCommand(id: 1, op: 2, package: "org.example.player")))
        try shell.writeStdin(command, wait: .seconds(5))
        #expect(try shell.readStdout() == MediaBridgeGuestFrames.result(id: 1, status: 0))
        #expect(try shell.readStdout() == nil)
        #expect(shell.exitStatus == 0)
        #expect(received.frames == [command])
        // The service was asked for exactly what the host runs.
        #expect(adbd.servicesOpened == [Self.service])
    }

    @Test func aWriteWaitsForTheOneBeforeItAndGivesUpAfterItsTime() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in _ = try stream.receive(); _ = try stream.receive() }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        try shell.writeStdin(Data([1]), wait: .seconds(2))
        // Nobody reads, so the first write's OKAY is not taken in: the second waits.
        let started = Date()
        #expect(throws: AdbError.timedOut) { try shell.writeStdin(Data([2]), wait: .milliseconds(300)) }
        #expect(Date().timeIntervalSince(started) < 5)
        shell.abort()
    }

    @Test func aWriteIsSplitAtTheSizeTheConnectionNegotiated() throws {
        // adbd takes 128 bytes a message; a valid package name of 140 bytes makes a command of 163 bytes,
        // and the shell packet around it 168.
        let chunks = FrameBox()
        let adbd = FakeAdbd(maxData: 128, services: [Self.service: { stream in
            while let chunk = try stream.receive() { chunks.add(chunk) }
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        let package = String(repeating: "a", count: 70) + "." + String(repeating: "b", count: 69)
        let command = try #require(MediaBridgeEncoder.frame(for: MediaBridgeCommand(id: 1, op: 2, package: package)))
        #expect(command.count == 163)
        // The reader thread takes the acknowledgements, as the client's stream does.
        let reader = Thread { while (try? shell.readStdout()) != nil {} }
        reader.start()
        try shell.writeStdin(command, wait: .seconds(5))
        #expect(waitUntil { chunks.frames.reduce(0) { $0 + $1.count } >= 168 })
        shell.abort()
        let sizes = chunks.frames.map(\.count)
        #expect(sizes.allSatisfy { $0 <= 128 }, "\(sizes)")
        // The pieces are the one shell packet, and its data is the command.
        var decoder = ShellV2Decoder()
        let packets = try chunks.frames.flatMap { try decoder.feed($0) }
        #expect(packets.count == 1 && packets.first?.id == ShellPacket.stdin && packets.first?.data == command)
    }

    /// Runs `body` on a thread of its own and says whether it was over within `seconds`; what it
    /// threw, if it threw, comes back too. A body that is stuck in a blocking call fails the test
    /// without holding the run. The bound is the test's, far above the deadline under test: the
    /// deadline's timer is a dispatch timer, which a host busy with the whole suite serves late.
    private func finishes(within seconds: Double, _ body: @escaping @Sendable () throws -> Void) -> (Bool, Error?) {
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var error: Error?
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do { try body() } catch { outcome.lock.withLock { outcome.error = error } }
            done.signal()
        }
        thread.start()
        let finished = done.wait(timeout: .now() + seconds) == .success
        return (finished, outcome.lock.withLock { outcome.error })
    }

    @Test func aSendThatTheSocketDoesNotTakeEndsTheStreamWithinItsTime() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in _ = try stream.receive() }])
        let transport = BackpressuredTransport(adbd.client)
        defer { transport.shutdown(); adbd.shutdown() }
        let connection = AdbConnection(transport: transport)
        try connection.handshake(signer: nil)
        let shell = try AdbInteractiveShell(
            connection: connection, command: MediaBridgeProtocol.startCommand(), sendWait: .milliseconds(300))
        transport.stopTakingWrites()
        let (finished, error) = finishes(within: 20) { try shell.writeStdin(Data([1, 2, 3]), wait: .seconds(5)) }
        #expect(finished, "the write waited for the socket")
        #expect(error as? AdbError == .timedOut, "\(String(describing: error))")
        // The connection is down: no later write blocks behind the lock.
        let (later, laterError) = finishes(within: 20) { try shell.writeStdin(Data([4]), wait: .milliseconds(200)) }
        #expect(later && laterError != nil)
    }

    /// Blocks the dispatch pool: more blocked work items than the pool has threads, on every
    /// quality of service a timer may use, for `seconds`.
    private func starveDispatchPool(for seconds: Double) {
        let started = DispatchSemaphore(value: 0)
        for qos in [DispatchQoS.QoSClass.utility, .default, .userInitiated, .userInteractive, .background] {
            for _ in 0..<80 {
                DispatchQueue.global(qos: qos).async {
                    started.signal()
                    Thread.sleep(forTimeInterval: seconds)
                }
            }
        }
        // Most of them are running (the pool is full) before the test goes on.
        for _ in 0..<64 { _ = started.wait(timeout: .now() + 5) }
    }

    @Test func theDeadlineOfASendDoesNotWaitForADispatchPoolThatIsBlocked() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in _ = try stream.receive() }])
        let transport = BackpressuredTransport(adbd.client)
        defer { transport.shutdown(); adbd.shutdown() }
        let connection = AdbConnection(transport: transport)
        try connection.handshake(signer: nil)
        let shell = try AdbInteractiveShell(
            connection: connection, command: MediaBridgeProtocol.startCommand(), sendWait: .milliseconds(300))
        transport.stopTakingWrites()
        starveDispatchPool(for: 2.5)
        let (finished, error) = finishes(within: 1.5) { try shell.writeStdin(Data([1, 2, 3]), wait: .seconds(5)) }
        #expect(finished, "the deadline of a send waited for the dispatch pool")
        #expect(error as? AdbError == .timedOut, "\(String(describing: error))")
    }

    @Test func theAcknowledgementOfTheReaderIsBoundedToo() throws {
        let go = DispatchSemaphore(value: 0)
        let adbd = FakeAdbd(services: [Self.service: { stream in
            _ = go.wait(timeout: .now() + 10)
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([1])).encoded())
            _ = try stream.receive()
        }])
        let transport = BackpressuredTransport(adbd.client)
        defer { transport.shutdown(); adbd.shutdown() }
        let connection = AdbConnection(transport: transport)
        try connection.handshake(signer: nil)
        let shell = try AdbInteractiveShell(
            connection: connection, command: MediaBridgeProtocol.startCommand(), sendWait: .milliseconds(300))
        transport.stopTakingWrites()
        go.signal()
        // The tool writes; the reader's OKAY for it cannot be sent, and the read ends at the deadline.
        let (finished, error) = finishes(within: 20) { _ = try shell.readStdout() }
        #expect(finished, "the reader waited for the socket")
        #expect(error != nil)
    }

    @Test func aWriteFromAnotherThreadGoesWhileTheReaderBlocks() throws {
        let received = FrameBox()
        let adbd = FakeAdbd(services: [Self.service: { stream in
            try Self.read(stream) { frame in
                received.add(frame)
                try stream.send(ShellPacket(id: ShellPacket.stdout, data: MediaBridgeGuestFrames.result(id: UInt32(received.frames.count), status: 0)).encoded())
            }
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        let reader = Thread {
            // The reader thread's own loop: it blocks until the tool writes.
            while let chunk = try? shell.readStdout() { received.output(chunk) }
        }
        reader.start()
        for index in 0..<5 {
            let frame = try #require(MediaBridgeEncoder.frame(for: MediaBridgeCommand(id: UInt32(index), op: 1, package: "a.b")))
            try shell.writeStdin(frame, wait: .seconds(5))
        }
        #expect(waitUntil { received.frames.count == 5 && received.outputs.count == 5 })
        shell.abort()
    }

    @Test func standardErrorIsCountedAndTheStreamEndsWhenItIsTooMuch() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in
            for _ in 0..<80 {
                try stream.send(ShellPacket(id: ShellPacket.stderr, data: Data(repeating: 0x41, count: 1024)).encoded())
            }
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        #expect(throws: AdbShellLimit.standardError) { _ = try shell.readStdout() }
    }

    /// Traffic that carries no media, which adbd has no reason to send: each kind in a burst far over
    /// what the shell takes at once, with the shell's own clock held still so that nothing refills.
    @Test func trafficThatCarriesNoMediaIsChargedToABudget() throws {
        let kinds: [(String, @Sendable (FakeStream) throws -> Void)] = [
            ("empty standard output", { try $0.send(ShellPacket(id: ShellPacket.stdout, data: Data()).encoded()) }),
            ("unknown packet ids", { try $0.send(ShellPacket(id: 77, data: Data([1])).encoded()) }),
            ("empty standard error", { try $0.send(ShellPacket(id: ShellPacket.stderr, data: Data()).encoded()) }),
            ("empty writes", { try $0.send(Data()) }),
            ("acknowledgements nobody awaits", { try $0.raw(AdbWire.okay) }),
            ("messages of another stream", { try $0.raw(AdbWire.write, arg1: 99, payload: Data([1])) }),
            ("unknown commands", { try $0.raw(0x1234_5678) }),
        ]
        for (name, junk) in kinds {
            let adbd = FakeAdbd(services: [Self.service: { stream in
                for _ in 0..<400 { try junk(stream) }
                try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([9])).encoded())
            }])
            defer { adbd.shutdown() }
            let shell = try AdbInteractiveShell(
                connection: connect(adbd), command: MediaBridgeProtocol.startCommand(), clock: { 0 })
            let (finished, error) = finishes(within: 20) { _ = try shell.readStdout() }
            #expect(finished, "\(name): the reader took 400 messages and went on")
            #expect(error as? AdbShellLimit == .transport, "\(name): \(String(describing: error))")
        }
    }

    @Test func aSlowTrickleOfTrafficWithoutMediaEndsToo() throws {
        // The budget refills, so a peer that stays under its rate is not ended by it; but 2048 messages
        // that carry no media, with none in between, are as many as the host takes for nothing.
        let adbd = FakeAdbd(services: [Self.service: { stream in
            for _ in 0..<2600 { try stream.send(ShellPacket(id: 77, data: Data([1])).encoded()) }
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([9])).encoded())
        }])
        defer { adbd.shutdown() }
        let ticks = Ticks()
        let shell = try AdbInteractiveShell(
            connection: connect(adbd), command: MediaBridgeProtocol.startCommand(), clock: { ticks.next() })
        let (finished, error) = finishes(within: 10) { _ = try shell.readStdout() }
        #expect(finished && error as? AdbShellLimit == .transport, "\(String(describing: error))")
    }

    @Test func theBudgetRefillsWithTimeAndMediaIsNotCharged() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in
            // 600 packets that carry media: never charged.
            for _ in 0..<600 { try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([1])).encoded()) }
            // 60 of other kinds, which is half the burst.
            for _ in 0..<60 { try stream.send(ShellPacket(id: 77, data: Data([1])).encoded()) }
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([2])).encoded())
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(
            connection: connect(adbd), command: MediaBridgeProtocol.startCommand(), clock: { 0 })
        var count = 0
        while let chunk = try shell.readStdout(), chunk != Data([2]) { count += 1 }
        #expect(count == 600)
    }

    @Test func aPacketOfAnyOtherKindIsIgnored() throws {
        let adbd = FakeAdbd(services: [Self.service: { stream in
            try stream.send(ShellPacket(id: 77, data: Data([1, 2, 3])).encoded())
            try stream.send(ShellPacket(id: ShellPacket.closeStdin, data: Data()).encoded())
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data()).encoded())
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: Data([9])).encoded())
        }])
        defer { adbd.shutdown() }
        let shell = try AdbInteractiveShell(connection: connect(adbd), command: MediaBridgeProtocol.startCommand())
        #expect(try shell.readStdout() == Data([9]))
        #expect(try shell.readStdout() == nil)
    }

    // MARK: The client over adb

    @Test func theClientReadsTheSessionAndSendsCommandsOverAdb() async throws {
        let received = FrameBox()
        let adbd = FakeAdbd(services: [Self.service: { stream in
            var wire = MediaBridgeGuestFrames.hello()
            wire.append(MediaBridgeGuestFrames.artwork(id: 4, width: 2, height: 2))
            var now = MediaBridgeNowWire()
            now.artworkID = 4
            wire.append(now.frame())
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: wire).encoded())
            try Self.read(stream) { frame in
                received.add(frame)
                let id = frame.subdata(in: 8..<12)
                try stream.send(ShellPacket(
                    id: ShellPacket.stdout,
                    data: MediaBridgeGuestFrames.frame(type: 0x04, payload: id + Data([0]))).encoded())
            }
        }])
        defer { adbd.shutdown() }
        let clock = GuestRunClock()
        let connector = ScriptedConnector(transport: { adbd.client })
        let client = MediaBridgeClient(
            link: AdbMediaBridgeLink(connector: connector, signer: nil, clock: clock),
            timers: SystemMediaBridgeTimers(clock: clock))
        defer { client.reset() }
        var session: MediaSession?
        let deadline = Date(timeIntervalSinceNow: 10)
        while session == nil, Date() < deadline {
            if case .session(let found) = try await client.read().outcome { session = found }
            try await Task.sleep(for: .milliseconds(5))
        }
        let shown = try #require(session)
        #expect(shown.package == "org.example.player" && shown.artworkID == 1 && shown.source == .bridge)
        // The key is the host's token of the picture's frame, not the tool's id (4).
        #expect(client.artwork(id: 1)?.rgba.count == 16 && client.artwork(id: 4) == nil)
        #expect(try await client.send(.next, to: shown.package) == .sent)
        #expect(received.frames == [try #require(MediaBridgeEncoder.frame(for: MediaBridgeCommand(id: 1, op: 4, package: shown.package)))])
        #expect(connector.attemptCount == 1)
        // The reset ends the stream on the guest's side too.
        client.reset()
        #expect(waitUntil { adbd.servicesOpened.count == 1 && !client.isLive })
    }

    /// The client over a scripted adbd whose service is `script`, with short frame limits.
    private func client(_ script: @escaping @Sendable (FakeStream) throws -> Void) -> (MediaBridgeClient, FakeAdbd) {
        let adbd = FakeAdbd(services: [Self.service: script])
        let clock = GuestRunClock()
        var limits = MediaBridgeLimits()
        limits.frameIdle = 0.3
        limits.frameTotal = 0.5
        let client = MediaBridgeClient(
            link: AdbMediaBridgeLink(connector: ScriptedConnector(transport: { adbd.client }), signer: nil, clock: clock),
            timers: SystemMediaBridgeTimers(clock: clock), limits: limits)
        return (client, adbd)
    }

    @Test func aStallInsideAFrameOverAdbIsAViolationNotAPlainTimeout() async throws {
        let (client, adbd) = client { stream in
            let frame = MediaBridgeGuestFrames.now(MediaBridgeNow(serial: 0, session: nil))
            try stream.send(ShellPacket(
                id: ShellPacket.stdout, data: MediaBridgeGuestFrames.hello() + frame.prefix(5)).encoded())
            _ = try stream.receive()
        }
        defer { adbd.shutdown(); client.reset() }
        _ = try await client.read()
        #expect(waitUntil { client.lastViolationSeen == .stalled }, "\(String(describing: client.lastViolationSeen))")
        #expect(try await client.read().outcome == .session(nil))
    }

    @Test func tooMuchStandardErrorOverAdbIsAViolation() async throws {
        let (client, adbd) = client { stream in
            try stream.send(ShellPacket(id: ShellPacket.stdout, data: MediaBridgeGuestFrames.hello()).encoded())
            for _ in 0..<80 {
                try stream.send(ShellPacket(id: ShellPacket.stderr, data: Data(repeating: 0x41, count: 1024)).encoded())
            }
            _ = try stream.receive()
        }
        defer { adbd.shutdown(); client.reset() }
        _ = try await client.read()
        #expect(waitUntil { client.lastViolationSeen == .flood(.standardError) }, "\(String(describing: client.lastViolationSeen))")
        #expect(try await client.read().outcome == .session(nil))
    }

    @Test func aShellThatIsNeverOpenedIsAViolationWithinTheTimeOfHello() async throws {
        let adbd = FakeAdbd(services: [Self.service: { _ in }], silentOpen: true)
        let clock = GuestRunClock()
        var limits = MediaBridgeLimits()
        limits.helloWithin = 0.6
        let client = MediaBridgeClient(
            link: AdbMediaBridgeLink(connector: ScriptedConnector(transport: { adbd.client }), signer: nil, clock: clock),
            timers: SystemMediaBridgeTimers(clock: clock), limits: limits)
        defer { adbd.shutdown(); client.reset() }
        _ = try await client.read()
        #expect(waitUntil { client.lastViolationSeen == .stalled }, "\(String(describing: client.lastViolationSeen))")
    }

    @Test func aGuestThatCannotBeReachedIsAFailureNotAHang() async throws {
        let clock = GuestRunClock()
        let connector = ScriptedConnector(failures: Array(repeating: .guestGone, count: 3), transport: { CountingTransport() })
        let client = MediaBridgeClient(
            link: AdbMediaBridgeLink(connector: connector, signer: nil, clock: clock),
            timers: SystemMediaBridgeTimers(clock: clock))
        defer { client.reset() }
        #expect(try await client.read().outcome == .unreadable)
        #expect(waitUntil { client.streamsStarted == 1 })
        #expect(try await client.send(.play, to: "a.b") == .noSuchSession)
    }
}

private final class FrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var inputs: [Data] = []
    private var outs: [Data] = []
    var frames: [Data] { lock.withLock { inputs } }
    var outputs: [Data] { lock.withLock { outs } }
    func add(_ frame: Data) { lock.withLock { inputs.append(frame) } }
    func output(_ data: Data) { lock.withLock { outs.append(data) } }
}

private func waitUntil(_ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: 10)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return condition()
}

/// A transport whose writes block, from the moment a test says so, until the connection is shut down:
/// a peer that has stopped reading and whose socket buffer is full.
private final class BackpressuredTransport: AdbTransport, @unchecked Sendable {
    private let inner: any AdbTransport
    private let condition = NSCondition()
    private var blocked = false
    private var down = false

    init(_ inner: any AdbTransport) { self.inner = inner }

    func stopTakingWrites() { condition.withLock { blocked = true } }

    func readExactly(_ count: Int) throws -> Data { try inner.readExactly(count) }

    func writeAll(_ data: Data) throws {
        try condition.withLock {
            while blocked, !down { condition.wait() }
            if down { throw AdbError.guestGone }
        }
        try inner.writeAll(data)
    }

    func shutdown() {
        condition.withLock {
            down = true
            condition.broadcast()
        }
        inner.shutdown()
    }
}

/// A clock that is a second later every time it is read.
private final class Ticks: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func next() -> Double { lock.withLock { value += 1; return value } }
}
