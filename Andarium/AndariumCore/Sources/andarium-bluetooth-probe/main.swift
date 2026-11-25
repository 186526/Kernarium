// SPDX-License-Identifier: GPL-2.0-or-later

// A test-only tool that runs the real Bluetooth controller against a TCP port,
// where the macOS launcher's `--vsock-forward` reaches the guest HAL's stream
// (vsock 5561). The radio behind it is empty: no peer is ever heard. It prints
// one line for each thing the guest does and, at the end, the counters a test
// judges (violations, unknown opcodes). It is never linked into the
// application.

import AndariumCore
import AndariumCoreTestSupport
import Darwin
import Foundation

private struct Options {
    var host = "127.0.0.1"
    var port: UInt16?
    var seconds = 60

    init?(_ arguments: [String]) {
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--host": guard let value = iterator.next() else { return nil }; host = value
            case "--port": guard let value = iterator.next(), let port = UInt16(value) else { return nil }; self.port = port
            case "--seconds": guard let value = iterator.next(), let seconds = Int(value), seconds > 0 else { return nil }; self.seconds = seconds
            default: return nil
            }
        }
        guard port != nil else { return nil }
    }
}

private func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// A TCP connection to the forwarded port, or nil.
private func connectStream(host: String, port: UInt16) -> Int32? {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    var noSignal: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
        close(descriptor)
        return nil
    }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard result == 0 else {
        close(descriptor)
        return nil
    }
    return descriptor
}

guard let options = Options(Array(CommandLine.arguments.dropFirst())), let port = options.port else {
    FileHandle.standardError.write(Data("usage: andarium-bluetooth-probe --port <port> [--host <ipv4>] [--seconds <n>]\n".utf8))
    exit(2)
}

// The deadline of the whole run, and of waiting for the guest's HAL.
let deadline = now() + UInt64(options.seconds) * BluetoothLimits.nanosecondsPerSecond
var descriptor: Int32?
while descriptor == nil, now() < deadline {
    descriptor = connectStream(host: options.host, port: port)
    if descriptor == nil { usleep(250_000) }
}
guard let stream = descriptor else {
    FileHandle.standardError.write(Data("andarium-bluetooth-probe: no HAL answered\n".utf8))
    exit(1)
}
say("connected")

let link = ScriptedHciLink()
let address = HciAddress.randomLocal(using: HciController.systemRandom)
let controller = HciController(address: address, link: link, clock: now, log: { say("log \($0)") })
link.events = controller
controller.streamOpened()

var hostFrames = BluetoothHostFrameReader()
var lastScanning: Bool?
var commands = 0

/// Writes what the controller has for the guest; false when the stream failed.
@MainActor func flush() -> Bool {
    while controller.outputByteCount > 0 {
        let bytes = controller.peekOutput(maxBytes: BluetoothLimits.streamReadBuffer)
        let sent = bytes.withUnsafeBytes { Darwin.send(stream, $0.baseAddress, $0.count, 0) }
        if sent < 0, errno == EINTR { continue }
        guard sent > 0 else { return false }
        for frame in hostFrames.feed(bytes.prefix(sent)).frames {
            switch frame {
            case .control(let kind, _): say("host control \(kind)")
            default: break
            }
        }
        controller.consumeOutput(sent)
    }
    return true
}

var alive = flush()
var buffer = [UInt8](repeating: 0, count: BluetoothLimits.streamReadBuffer)
while alive, controller.violation == nil, now() < deadline {
    // One reading of the clock decides both whether to wait and for how long: the deadline may pass
    // between two readings, and the difference of the second from it would then be negative.
    let sampled = now()
    let wake = min(controller.nextDeadline ?? deadline, deadline)
    let wait = wake > sampled ? Int32(min((wake - sampled) / BluetoothLimits.nanosecondsPerMillisecond + 1, 1000)) : 0
    var poller = pollfd(fd: stream, events: Int16(POLLIN), revents: 0)
    let ready = poll(&poller, 1, wait)
    if ready > 0 {
        let count = read(stream, &buffer, buffer.count)
        if count <= 0 {
            say("guest closed the stream")
            break
        }
        controller.receive(buffer[0..<count])
    }
    controller.tick()
    for call in link.calls {
        if case .scanning(let on) = call, lastScanning != on {
            lastScanning = on
            say("scan \(on ? "on" : "off")")
        }
    }
    link.clearCalls()
    alive = flush()
    commands = controller.counters.commandsAnswered
}
controller.streamClosed()
close(stream)
let counters = controller.counters
say("commands \(commands)")
say("violations \(counters.totalViolationCloses)")
say("unknown-opcodes \(counters.unknownCommands)")
for opcode in counters.unknownOpcodes { say("unknown-opcode 0x\(String(format: "%04x", opcode))") }
say("done")
