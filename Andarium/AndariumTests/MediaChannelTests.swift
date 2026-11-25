// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import GuestHostCore
import Testing
@testable import Andarium

/// The media channel between a source and the policy: when it reads, whom it
/// asks, and which frames it lets through.
@MainActor
private final class Effects: PauseEffects, MediaBackgroundEffects {
    var display: Bool? = true
    func holdGuestGPU() {}
    func releaseGuestGPU() {}
    func flushGuest(until deadline: DispatchTime?) {}
    func quiesceGuest(reason: String, until deadline: DispatchTime?) {}
    func resumeGuest(finished: @escaping @MainActor () -> Void) { finished() }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) { finished() }
    func guestProcessorTime() async -> UInt64? { 5 }

    func armGuestGPUHold(after seconds: TimeInterval) {}
    var guestDisplayActive: Bool? { display }
    func pressPowerKey() { display = !(display ?? true) }
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool { display == false }
    func setPageCacheTrimming(_ enabled: Bool) {}
    func setBackgroundThrottle(_ enabled: Bool) {}
    func setMicrophoneClosed(_ closed: Bool) {}
    func setAudioBackground(_ mode: AudioBackground) {}
    func dispatchMedia(_ op: AndroidMediaOp, package: String) {}
}

@MainActor
private final class ManualHandle: PauseTimerHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

/// Timers that run when the test moves time.
@MainActor
private final class ManualTimers: PauseTimers {
    private struct Entry {
        var due: Double
        var action: @MainActor () -> Void
        var handle: ManualHandle
    }
    var now = 1_000.0
    private var entries: [Entry] = []

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        let handle = ManualHandle()
        entries.append(Entry(due: now + seconds, action: action, handle: handle))
        return handle
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle { ManualHandle() }

    var pending: Int { entries.filter { !$0.handle.cancelled }.count }

    func advance(by seconds: Double) {
        let target = now + seconds
        while let next = entries.filter({ !$0.handle.cancelled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            entries.removeAll { $0.handle === next.handle }
            next.action()
        }
        now = target
    }
}

/// A source whose reads wait for the test to answer them.
private final class GatedSource: MediaSource, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<MediaReading, Never>] = []
    private var readCount = 0
    private var sentCommands: [(AndroidMediaOp, String)] = []
    /// An answer for every read from now on; nil gates each read.
    private var standing: MediaReading?

    var reads: Int { lock.withLock { readCount } }
    var sent: [(AndroidMediaOp, String)] { lock.withLock { sentCommands } }
    var pendingReads: Int { lock.withLock { waiting.count } }

    func answerAlways(_ reading: MediaReading) {
        let release = lock.withLock { () -> [CheckedContinuation<MediaReading, Never>] in
            standing = reading
            defer { waiting = [] }
            return waiting
        }
        for continuation in release { continuation.resume(returning: reading) }
    }

    func answerOne(_ reading: MediaReading) {
        let next = lock.withLock { () -> CheckedContinuation<MediaReading, Never>? in
            waiting.isEmpty ? nil : waiting.removeFirst()
        }
        next?.resume(returning: reading)
    }

    func read() async throws -> MediaReading {
        let immediate = lock.withLock { () -> MediaReading? in
            readCount += 1
            return standing
        }
        if let immediate { return immediate }
        return await withCheckedContinuation { continuation in
            lock.withLock { waiting.append(continuation) }
        }
    }

    func send(_ op: AndroidMediaOp, to package: String) async throws -> MediaSendResult {
        lock.withLock { sentCommands.append((op, package)) }
        return .sent
    }

    private var changed: (@Sendable () -> Void)?
    private var resetCount = 0

    func observe(_ changed: @escaping @Sendable () -> Void) {
        lock.withLock { self.changed = changed }
    }

    func reset() {
        lock.withLock { resetCount += 1 }
    }

    var resets: Int { lock.withLock { resetCount } }

    /// The source tells the channel that it has something new.
    func fireChange() {
        let handler = lock.withLock { changed }
        handler?()
    }
}

@MainActor
private struct Rig {
    let source = GatedSource()
    let timers = ManualTimers()
    let effects = Effects()
    let controller: PauseController
    let channel: MediaChannel

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-media-channel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = PauseMarker(url: directory.appendingPathComponent("pause.json"))
        let timers = timers
        controller = PauseController(
            effects: effects, marker: marker, spaceWait: { _ in },
            media: MediaBackground(
                effects: effects, timers: timers, mode: { .media }, run: { MediaRunConditions() },
                now: { timers.now }))
        channel = MediaChannel(source: source, pause: controller, timers: timers)
        controller.guestDidStart()
    }

    static func reading(_ title: String = "Tone") -> MediaReading {
        MediaReading(
            outcome: .session(
                MediaSession(
                    package: "com.example.music", state: AndroidPlayback.playing, positionMs: 1_000,
                    actions: [.play, .pause], title: title, artist: "Probe")),
            uptimeMs: nil)
    }

    /// Lets what the main actor has queued run.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func until(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

@MainActor
struct MediaChannelTests {
    @Test func theOutputStartingTriggersARead() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.source.reads == 1 })
        #expect(await rig.until { rig.controller.mediaState.session?.title == "Tone" })
    }

    @Test func aReadFromTheSourceReachesThePolicyAsTheSessionOfTheRun() async throws {
        let rig = try Rig()
        rig.controller.audioEvent(.outputStarted)
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.source.pendingReads == 1 })
        #expect(rig.controller.mediaState.session == nil)
        rig.source.answerOne(Rig.reading("Song"))
        #expect(await rig.until { rig.controller.mediaState.session?.title == "Song" })
    }

    @Test func whileSoundPlaysTheSessionIsReadAgainEveryTenSeconds() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.source.reads == 1 && rig.timers.pending == 1 })
        rig.timers.advance(by: 9)
        await rig.settle()
        #expect(rig.source.reads == 1)
        rig.timers.advance(by: 1.5)
        #expect(await rig.until { rig.source.reads == 2 })
        #expect(await rig.until { rig.timers.pending == 1 })
        // The output stops: one last read says what the media became, and
        // then neither a read nor a timer is left.
        rig.channel.audio(.outputStopped)
        #expect(await rig.until { rig.source.reads == 3 })
        #expect(await rig.until { rig.timers.pending == 0 })
        rig.timers.advance(by: 60)
        await rig.settle()
        #expect(rig.source.reads == 3)
    }

    @Test func aGuestThatCannotBeAskedIsNotRead() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        // A run that has ended: nothing is asked of its guest.
        rig.controller.guestDidEnd()
        #expect(!rig.controller.guestCanBeAsked)
        rig.channel.audio(.outputStarted)
        await rig.settle()
        #expect(rig.source.reads == 0)
    }

    @Test func aFrameOfAnEarlierRunIsDropped() async throws {
        let rig = try Rig()
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.source.pendingReads == 1 })
        // The guest restarts while the read is out: its answer is of the old
        // run's kernel.
        rig.controller.guestDidRestart()
        rig.source.answerOne(Rig.reading("Old"))
        await rig.settle()
        #expect(rig.controller.mediaState.session == nil)
    }

    @Test func resetForgetsTheReadInFlightAndTheTimer() async throws {
        let rig = try Rig()
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.source.pendingReads == 1 })
        rig.channel.reset()
        rig.source.answerOne(Rig.reading("Late"))
        await rig.settle()
        #expect(rig.controller.mediaState.session == nil)
        #expect(rig.timers.pending == 0)
        // A new run reads again from the start.
        rig.source.answerAlways(Rig.reading("New"))
        rig.channel.audio(.outputStarted)
        #expect(await rig.until { rig.controller.mediaState.session?.title == "New" })
    }

    @Test func aSourceThatSaysItChangedIsReadWithoutTheOutputSayingAnything() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading("Pushed"))
        rig.source.fireChange()
        #expect(await rig.until { rig.source.reads == 1 })
        #expect(await rig.until { rig.controller.mediaState.session?.title == "Pushed" })
        // No stream plays, so no timer follows.
        #expect(await rig.until { rig.timers.pending == 0 })
    }

    @Test func aChangeWhileAReadIsOutMakesOneMoreReadAndNoMore() async throws {
        let rig = try Rig()
        rig.source.fireChange()
        #expect(await rig.until { rig.source.pendingReads == 1 })
        for _ in 0..<10 { rig.source.fireChange() }
        await rig.settle()
        #expect(rig.source.reads == 1)
        rig.source.answerAlways(Rig.reading("Latest"))
        #expect(await rig.until { rig.source.reads == 2 })
        #expect(await rig.until { rig.controller.mediaState.session?.title == "Latest" })
    }

    @Test func aChangeReportedBeforeAResetDoesNotReadInTheNewRun() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        // The source reports a change and the run ends before the main actor gets to it.
        rig.source.fireChange()
        rig.channel.reset()
        await rig.settle()
        #expect(rig.source.reads == 0, "a notice of the run that ended read the source of the next one")
        // A change of the new run is read.
        rig.source.fireChange()
        #expect(await rig.until { rig.source.reads == 1 })
    }

    @Test func aBurstOfChangesWhileTheActorIsBusyIsOneRead() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        for _ in 0..<5_000 { rig.source.fireChange() }
        await rig.settle()
        #expect(await rig.until { rig.source.reads >= 1 })
        await rig.settle()
        #expect(rig.source.reads == 1, "\(rig.source.reads) reads for one burst")
    }

    @Test func resetAndTheEndOfTheChannelLetTheSourceGo() async throws {
        let rig = try Rig()
        rig.channel.reset()
        #expect(rig.source.resets == 1)
        let source = rig.source
        do {
            let controller = rig.controller
            var channel: MediaChannel? = MediaChannel(source: source, pause: controller, timers: rig.timers)
            channel = nil
            _ = channel
        }
        await rig.settle()
        #expect(source.resets == 2)
    }

    @Test func aCommandIsSentToTheSessionAndTheSessionIsReadOnceAndroidSettles() async throws {
        let rig = try Rig()
        rig.source.answerAlways(Rig.reading())
        rig.channel.send(.pause, to: "com.example.music")
        #expect(await rig.until { rig.source.sent.count == 1 })
        #expect(rig.source.sent.first?.0 == .pause)
        #expect(rig.source.sent.first?.1 == "com.example.music")
        #expect(await rig.until { rig.timers.pending == 1 })
        #expect(rig.source.reads == 0)
        rig.timers.advance(by: 1.5)
        #expect(await rig.until { rig.source.reads == 1 })
    }
}
