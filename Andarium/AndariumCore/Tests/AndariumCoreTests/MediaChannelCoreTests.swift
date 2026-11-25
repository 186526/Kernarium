// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// A shell that answers each command with a fixed text and exit code.
private final class ScriptedShell: GuestShell, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: GuestShellOutput]
    private(set) var commands: [String] = []

    init(_ answers: [String: GuestShellOutput]) { self.answers = answers }

    func set(_ command: String, _ output: GuestShellOutput) { lock.withLock { answers[command] = output } }

    func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
        lock.withLock {
            commands.append(command)
            return answers[command] ?? GuestShellOutput(text: "", exitCode: 127)
        }
    }
}

private func fixture(_ name: String) throws -> String {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { url.deleteLastPathComponent() }
    return try String(contentsOf: url.appendingPathComponent("tests/unit/andarium/fixtures/\(name)"), encoding: .utf8)
}

struct MediaChannelCoreTests {
    // MARK: The dump reader

    @Test func theReadCommandPutsAndroidsClockFirst() {
        #expect(DumpMediaSource.readCommand.hasPrefix("dumpsys alarm | grep -m1 -o 'nowELAPSED=[0-9]*';"))
        #expect(DumpMediaSource.readCommand.hasSuffix("dumpsys media_session"))
    }

    @Test func theDispatchCommandIsAFixedKeyword() {
        #expect(DumpMediaSource.dispatchCommand(for: .play) == "cmd media_session dispatch play")
        #expect(DumpMediaSource.dispatchCommand(for: .fastForward) == "cmd media_session dispatch fast-forward")
        // A seek needs the media bridge.
        #expect(DumpMediaSource.dispatchCommand(for: .seek(positionMs: 5)) == nil)
    }

    @Test func aCompleteDumpGivesTheChosenSession() async throws {
        let text = try fixture("media-session-dump-r29.txt")
        let source = DumpMediaSource(shell: ScriptedShell([DumpMediaSource.readCommand: .init(text: text, exitCode: 0)]))
        let reading = try await source.read()
        guard case .session(let session?) = reading.outcome else {
            Issue.record("no session: \(reading)")
            return
        }
        #expect(session.package == "org.lineageos.twelve")
        #expect(session.isPlaying)
        #expect(session.source == .dump)
        #expect(reading.uptimeMs != nil)
    }

    @Test func aCompleteDumpWithNoSessionSaysSo() async throws {
        let text = try fixture("media-session-dump-r29-no-session.txt")
        let source = DumpMediaSource(shell: ScriptedShell([DumpMediaSource.readCommand: .init(text: text, exitCode: 0)]))
        #expect(try await source.read().outcome == .session(nil))
    }

    @Test func anIncompleteOrEmptyAnswerSaysNothingSoWhatIsKnownStays() async throws {
        let text = try fixture("media-session-dump-r29.txt")
        // Cut in the middle of the first session.
        let cut = String(text.prefix(text.count / 2))
        for answer in [cut, "", "dumpsys: not found\n"] {
            let source = DumpMediaSource(shell: ScriptedShell([DumpMediaSource.readCommand: .init(text: answer, exitCode: 0)]))
            #expect(try await source.read().outcome == .unreadable, "\(answer.prefix(20))")
        }
    }

    @Test func aCommandReachesOnlyTheMediaButtonSessionTheLastReadingNamed() async throws {
        let text = try fixture("media-session-dump-r29.txt")
        let shell = ScriptedShell([
            DumpMediaSource.readCommand: .init(text: text, exitCode: 0),
            "cmd media_session dispatch pause": .init(text: "", exitCode: 0),
            "cmd media_session dispatch next": .init(text: "", exitCode: 1),
        ])
        let source = DumpMediaSource(shell: shell)
        // Nothing has been read: nothing is reachable.
        #expect(try await source.send(.pause, to: "org.lineageos.twelve") == .noSuchSession)
        _ = try await source.read()
        #expect(try await source.send(.pause, to: "org.lineageos.twelve") == .sent)
        #expect(try await source.send(.next, to: "org.lineageos.twelve") == .failed)
        // Another package is not the one the key would reach.
        #expect(try await source.send(.pause, to: "com.example.other") == .noSuchSession)
        #expect(try await source.send(.seek(positionMs: 1), to: "org.lineageos.twelve") == .notSupported)
        #expect(shell.commands.filter { $0.hasPrefix("cmd ") } == [
            "cmd media_session dispatch pause", "cmd media_session dispatch next",
        ])
    }

    // MARK: The schedule

    @Test func aStreamsStartReadsAndThenReadsEveryTenSecondsWhileItRuns() {
        var schedule = MediaReadScheduler()
        #expect(schedule.audio(.outputStarted) == .read)
        #expect(schedule.readFinished() == .arm(after: 10))
        #expect(schedule.timerFired() == .read)
        #expect(schedule.readFinished() == .arm(after: 10))
    }

    @Test func aStreamsStopReadsOnceMoreAndThenStops() {
        var schedule = MediaReadScheduler()
        _ = schedule.audio(.outputStarted)
        _ = schedule.readFinished()
        #expect(schedule.audio(.outputStopped) == .read)
        #expect(schedule.readFinished() == .none)
        // A release after the stop says nothing new.
        #expect(schedule.audio(.outputReleased) == .none)
    }

    @Test func aSilentGuestIsNeverRead() {
        var schedule = MediaReadScheduler()
        for event in [AudioEvent.silence, .sound, .interruptionBegan, .interruptionEnded(shouldResume: true), .routeLost] {
            #expect(schedule.audio(event) == .none)
        }
        #expect(schedule.audio(.outputStopped) == .none)
        #expect(schedule.audio(.outputReleased) == .none)
        #expect(!schedule.streamRunning && !schedule.reading)
    }

    @Test func atMostOneReadIsInFlightAndATriggerMeanwhileReadsOnceMore() {
        var schedule = MediaReadScheduler()
        #expect(schedule.audio(.outputStarted) == .read)
        #expect(schedule.audio(.outputStopped) == .none)
        #expect(schedule.audio(.outputStarted) == .none)
        #expect(schedule.timerFired() == .none)
        // One more read for all that arrived, then the interval.
        #expect(schedule.readFinished() == .read)
        #expect(schedule.readFinished() == .arm(after: 10))
    }

    @Test func aCommandReadsAfterTheSessionSettles() {
        var schedule = MediaReadScheduler()
        #expect(schedule.commandSent() == .arm(after: 1))
        #expect(schedule.timerFired() == .read)
        #expect(schedule.readFinished() == .none)
    }

    @Test func aSourceThatSaysItChangedIsReadAtOnceWhetherOrNotSoundPlaysAndOneReadAtATime() {
        var schedule = MediaReadScheduler()
        #expect(schedule.sourceChanged() == .read)
        // One more for what arrived meanwhile, and no timer: no stream plays.
        #expect(schedule.sourceChanged() == .none)
        #expect(schedule.readFinished() == .read)
        #expect(schedule.readFinished() == .none)
    }

    @Test func aNewRunForgetsEverything() {
        var schedule = MediaReadScheduler()
        _ = schedule.audio(.outputStarted)
        #expect(schedule.reset() == .cancelTimer)
        #expect(schedule == MediaReadScheduler())
    }
}

@Suite struct AndroidAppCatalogPackageTests {
    private func app(_ package: String, _ activity: String, _ label: String) -> AndroidApp {
        AndroidApp(
            component: AndroidComponent(packageName: package, activityClass: activity)!, label: label, builtIn: false,
            iconTag: "tag")
    }

    @Test func aPackageFindsItsFirstLauncher() {
        let catalog = AndroidAppCatalog(
            listedAt: Date(timeIntervalSince1970: 0), digest: nil,
            apps: [
                app("com.example.player", "com.example.player.Main", "Player"),
                app("com.example.player", "com.example.player.Other", "Player Two"),
                app("com.example.other", "com.example.other.Main", "Other"),
            ])
        #expect(catalog.app(forPackage: "com.example.player")?.label == "Player")
        #expect(catalog.app(forPackage: "com.example.other")?.label == "Other")
        #expect(catalog.app(forPackage: "com.example.missing") == nil)
        // A package is whole: a prefix of one is another package.
        #expect(catalog.app(forPackage: "com.example") == nil)
    }
}
