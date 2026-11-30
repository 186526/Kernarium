// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// What `cmd audio set-hardening disable` printed in the shell of an Android 17 guest that took it: one line, and
/// a zero status.
private let appliedText = "calling AudioManager.setHardeningOverride(HARDENING_DISABLE)\n"

/// What the command framework prints for a call that threw, after the line the command prints first.
private let refusedText = """
    calling AudioManager.setHardeningOverride(HARDENING_DISABLE)
    Exception occurred while executing 'set-hardening':
    java.lang.SecurityException: Permission Denial
    \tat com.android.server.audio.AudioService.setHardeningOverride(AudioService.java:1)

    """

private let applied = GuestShellOutput(text: appliedText, exitCode: 0)
private let refused = GuestShellOutput(text: refusedText, exitCode: 255)

/// The guest's shell as a script: each command takes the next step, and the last step repeats. A step either
/// answers or fails to reach the guest.
private final class ScriptedShell: @unchecked Sendable {
    enum Step: Sendable {
        case answer(GuestShellOutput)
        case unreachable
        /// Parks the command until `release` says what it ends with.
        case parked
    }

    struct Unreachable: Error {}

    private let lock = NSLock()
    private var steps: [Step]
    private var parked: [CheckedContinuation<GuestShellOutput, Error>] = []
    private(set) var commands: [String] = []
    private(set) var limits: [Duration] = []

    init(_ steps: [Step]) { self.steps = steps }

    var count: Int { lock.withLock { commands.count } }
    var parkedCount: Int { lock.withLock { parked.count } }

    func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
        let step = lock.withLock { () -> Step in
            commands.append(command)
            limits.append(limit)
            return steps.count > 1 ? steps.removeFirst() : steps[0]
        }
        switch step {
        case let .answer(output): return output
        case .unreachable: throw Unreachable()
        case .parked:
            return try await withCheckedThrowingContinuation { continuation in
                lock.withLock { parked.append(continuation) }
            }
        }
    }

    /// Ends the parked commands with `result`.
    func release(_ result: Result<GuestShellOutput, Error>) {
        let all = lock.withLock { () -> [CheckedContinuation<GuestShellOutput, Error>] in
            defer { parked = [] }
            return parked
        }
        for continuation in all { continuation.resume(with: result) }
    }
}

/// The guest's running clock and its waits, in virtual time: a wait is over at once and moves the clock.
private final class VirtualTime: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed = Duration.zero
    private(set) var waits: [Duration] = []

    var now: Duration { lock.withLock { elapsed } }

    func sleep(_ duration: Duration) async throws {
        lock.withLock {
            elapsed += duration
            waits.append(duration)
        }
        try Task.checkCancellation()
        await Task.yield()
    }
}

private final class Console: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [String] = []
    var lines: [String] { lock.withLock { written } }
    func write(_ line: String) { lock.withLock { written.append(line) } }
}

private struct Rig {
    let shell: ScriptedShell
    let time: VirtualTime
    let console: Console
    let hardening: AudioHardeningOff

    init(_ steps: [ScriptedShell.Step]) {
        let shell = ScriptedShell(steps)
        let time = VirtualTime()
        let console = Console()
        self.shell = shell
        self.time = time
        self.console = console
        hardening = AudioHardeningOff(
            shell: { try await shell.run($0, limit: $1) }, now: { time.now },
            sleep: { try await time.sleep($0) }, report: { console.write($0) })
    }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    // A bound only for a test that fails: a loaded host takes long over the 85 attempts of a refused boot.
    let deadline = ContinuousClock.now + .seconds(60)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

struct AudioHardeningAnswerTests {
    @Test func theCommandIsTheShellsOwn() {
        #expect(AudioHardening.disableCommand == "cmd audio set-hardening disable")
    }

    @Test func theLineTheCommandPrintsWithAZeroStatusIsSuccess() {
        #expect(AudioHardening.answer(applied) == .off)
    }

    @Test func aCallThatThrewAfterThePrintedLineIsNotSuccessWhateverTheStatus() {
        for code in [0, 255] {
            let answer = AudioHardening.answer(GuestShellOutput(text: refusedText, exitCode: code))
            guard case let .stays(reason) = answer else {
                Issue.record("exit \(code): an exception was read as success")
                continue
            }
            #expect(reason.contains("Exception occurred while executing 'set-hardening':"), "\(reason)")
            #expect(reason.hasPrefix("exit \(code), "), "\(reason)")
        }
    }

    @Test func aNonZeroStatusIsNotSuccessAndTheReasonKeepsTheFirstLineThatIsNotTheCall() {
        let bad = GuestShellOutput(text: "Error: invalid hardening mode: bogus\n", exitCode: 1)
        #expect(AudioHardening.answer(bad) == .stays(reason: "exit 1, Error: invalid hardening mode: bogus"))
        let late = GuestShellOutput(text: appliedText, exitCode: 1)
        #expect(AudioHardening.answer(late) == .stays(reason: "exit 1, no text"))
    }

    @Test func noAnswerAnEmptyAnswerAndAStreamThatEndedWithoutAStatusAreNotSuccess() {
        #expect(AudioHardening.answer(nil) == .stays(reason: "no answer"))
        #expect(AudioHardening.answer(GuestShellOutput(text: "", exitCode: 0)) == .stays(reason: "exit 0, no text"))
        #expect(AudioHardening.answer(GuestShellOutput(text: appliedText, exitCode: nil)) == .stays(reason: "exit none, no text"))
    }

    @Test func aLongReasonIsCutAndStaysOnOneLine() {
        let long = String(repeating: "x", count: 500)
        guard case let .stays(reason) = AudioHardening.answer(GuestShellOutput(text: "\(long)\nsecond\n", exitCode: 2)) else {
            Issue.record("not a refusal")
            return
        }
        #expect(reason == "exit 2, \(String(repeating: "x", count: 160))")
    }
}

struct AudioHardeningBootTests {
    @Test func aBootThatCompletesIssuesTheCommandOnceAndStopsAtTheFirstSuccess() async {
        let rig = Rig([.answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.console.lines.count == 1 })
        // Whatever else reports this boot's completion, and a slow second look, sends nothing.
        rig.hardening.guestBooted()
        rig.hardening.guestBooted()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.shell.commands == [AudioHardening.disableCommand])
        #expect(rig.shell.limits == [AudioHardeningOff.commandLimit])
        #expect(rig.time.waits.isEmpty)
        #expect(rig.console.lines == ["Andarium: the guest's audio hardening is off, 0.0 s after boot completion"])
    }

    @Test func nothingIsSentBeforeTheBootCompletes() async {
        let rig = Rig([.answer(applied)])
        try? await Task.sleep(for: .milliseconds(30))
        #expect(rig.shell.count == 0 && rig.hardening.phase == .waiting && rig.hardening.boots == 0)
        rig.hardening.guestRestarting()
        #expect(rig.shell.count == 0 && rig.hardening.phase == .waiting)
    }

    @Test func aShellThatIsNotUpYetIsAskedAgainEveryTwoSecondsUntilItAnswers() async {
        let rig = Rig([.unreachable, .unreachable, .answer(GuestShellOutput(text: "", exitCode: 127)), .answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.console.lines.count == 1 })
        #expect(rig.shell.count == 4, "no command after the first success")
        #expect(rig.time.waits == [.seconds(2), .seconds(2), .seconds(2)])
        #expect(rig.console.lines == ["Andarium: the guest's audio hardening is off, 6.0 s after boot completion (attempt 4)"])
    }

    @Test func aRefusedCommandIsAskedAgainAndTheFirstAnswerThatSucceedsEndsIt() async {
        let rig = Rig([.answer(refused), .answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.console.lines.count == 1 })
        #expect(rig.shell.count == 2)
        #expect(rig.console.lines.count == 1 && rig.console.lines[0].contains("(attempt 2)"), "\(rig.console.lines)")
    }

    @Test func aBootTheGuestNeverTookGivesUpAtTheBoundAndSaysWhatTheGuestAnswered() async {
        let rig = Rig([.answer(refused)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .gaveUp && rig.console.lines.count == 1 })
        // Every 2 s for the first minute (30 attempts: at 0, 2 ... 58 s), then every 10 s (at 60, 70 ... 600 s).
        let waits = rig.time.waits
        #expect(waits.prefix(30).allSatisfy { $0 == .seconds(2) } && waits.dropFirst(30).allSatisfy { $0 == .seconds(10) })
        #expect(waits.count == 84 && rig.shell.count == 85, "\(waits.count) waits, \(rig.shell.count) commands")
        #expect(rig.time.now == AudioHardeningOff.bound)
        #expect(rig.console.lines.count == 1)
        let line = rig.console.lines.first ?? ""
        #expect(line.hasPrefix("Andarium: the guest's audio hardening stays on after 85 attempts in 600.0 s: exit 255, "), "\(line)")
        #expect(line.contains("Exception occurred while executing 'set-hardening':"), "the guest's own answer: \(line)")
        // No more attempts in this boot.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.shell.count == 85)
    }

    @Test func aGuestThatNeverAnswersIsReportedAsNoAnswer() async {
        let rig = Rig([.unreachable])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .gaveUp && !rig.console.lines.isEmpty })
        #expect(rig.console.lines.last?.hasSuffix(": no answer") == true, "\(rig.console.lines)")
    }

    @Test func aBootThatSucceededIsTriedAgainAtTheNextBootOfTheRun() async {
        let rig = Rig([.answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.console.lines.count == 1 })
        // The guest restarts in place: Android's memory is new, and so is the override's state.
        rig.hardening.guestRestarting()
        #expect(rig.hardening.phase == .waiting)
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.shell.count == 2 && rig.console.lines.count == 2 })
        #expect(rig.hardening.boots == 2)
        #expect(rig.console.lines.count == 2)
        // A restart in the middle of the run does not make the same boot ask twice.
        rig.hardening.guestBooted()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(rig.shell.count == 2)
    }

    @Test func aBootThatGaveUpIsTriedAgainAtTheNextBoot() async {
        let rig = Rig([.answer(refused)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .gaveUp })
        let first = rig.shell.count
        rig.hardening.guestRestarting()
        rig.hardening.guestBooted()
        #expect(await eventually { rig.shell.count > first })
        #expect(rig.hardening.boots == 2)
    }

    @Test func aRestartCutsOffTheCommandInFlightAndItsLateAnswerIsNotTheNewBoots() async {
        let rig = Rig([.answer(refused), .parked, .answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.shell.parkedCount == 1 })
        rig.hardening.guestRestarting()
        #expect(rig.hardening.phase == .waiting)
        #expect(rig.console.lines.count == 1 && rig.console.lines[0].contains("the boot ended after 1 attempt: exit 255, "),
                "a boot whose guest had refused says so: \(rig.console.lines)")
        // The old boot's command answers after the restart began: it is nothing of the next boot's.
        rig.shell.release(.success(applied))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.hardening.phase == .waiting && rig.console.lines.count == 1 && rig.shell.count == 2)
        rig.hardening.guestBooted()
        #expect(await eventually { rig.hardening.phase == .off && rig.console.lines.count == 2 })
        #expect(rig.shell.count == 3 && rig.hardening.boots == 2)
    }

    @Test func aCommandThatEndsWithTheRunsCancellationLeavesNoLine() async {
        let rig = Rig([.parked, .answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.shell.parkedCount == 1 })
        rig.hardening.runEnded()
        rig.shell.release(.failure(CancellationError()))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.hardening.phase == .stopped && rig.console.lines.isEmpty && rig.shell.count == 1)
    }

    @Test func theRunEndingStopsEveryBootForGood() async {
        // The guest refused once; the second command is in flight when the run ends.
        let rig = Rig([.answer(refused), .parked, .answer(applied)])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.shell.parkedCount == 1 })
        rig.hardening.runEnded()
        #expect(rig.hardening.phase == .stopped)
        #expect(rig.console.lines.count == 1 && rig.console.lines[0].contains("the boot ended after 1 attempt: exit 255, "),
                "\(rig.console.lines)")
        // An answer that arrives after the end changes nothing, and nothing is asked again, for this boot or the next.
        rig.shell.release(.success(applied))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.shell.count == 2 && rig.hardening.phase == .stopped && rig.console.lines.count == 1)
        rig.hardening.guestBooted()
        rig.hardening.guestRestarting()
        rig.hardening.guestBooted()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(rig.shell.count == 2 && rig.hardening.phase == .stopped && rig.hardening.boots == 1)
    }

    @Test func aBootCutOffBeforeTheGuestAnsweredAnythingSaysNothing() async {
        let rig = Rig([.parked])
        rig.hardening.guestBooted()
        #expect(await eventually { rig.shell.parkedCount == 1 })
        rig.hardening.guestRestarting()
        rig.shell.release(.failure(CancellationError()))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(rig.console.lines.isEmpty)
    }
}
