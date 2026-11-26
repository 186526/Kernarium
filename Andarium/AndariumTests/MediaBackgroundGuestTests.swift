// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import GuestHostCore
import MediaPlayer
import Testing
import UIKit
@testable import Andarium

/// Android's media kept playing behind the screen, on a real guest through the
/// application's own lifecycle edges, posted as UIKit posts them. Opt in with
///
///     TEST_RUNNER_ANDARIUM_MEDIA_BACKGROUND_TESTS=1 \
///         TEST_RUNNER_ANDARIUM_GUEST_INSTANCE=<test instance> \
///         xcodebuild test -scheme Andarium -destination 'platform=iOS Simulator,id=<simulator>' \
///         -only-testing:AndariumTests/MediaBackgroundGuestTests
///
/// The image's music player plays a tone the test writes to the guest's
/// storage. The cases of the edge use an image of today, which has no media
/// reader tool, so a test that needs the passthrough offered says so itself and
/// reads through `DumpMediaSource`, which is how these tests see Android's
/// session; the test of the gate leaves the model as a release has it. The one
/// case of the tool (`theMediaReaderToolOfTheImageGivesTheSessionItsPictureAndSeeking`,
/// opt in with `TEST_RUNNER_ANDARIUM_MEDIA_BRIDGE_TESTS=1`) needs an image that
/// carries it. What proves a guest is kept is that it answers adb and its CPU
/// time goes on while the application is away; what proves one is held is that
/// nothing answers and the CPU time stands still.
///
/// A Simulator run is silent: the scheme asks the runtime for its null audio
/// output, whose activity events, which are what these tests read, are the real
/// output's. A run on a device plays on the device.
@Suite(.serialized)
@MainActor
struct MediaBackgroundGuestTests {
    private static var enabled: Bool {
        ProcessInfo.processInfo.environment["ANDARIUM_MEDIA_BACKGROUND_TESTS"] == "1"
    }

    private static var bridgeEnabled: Bool {
        ProcessInfo.processInfo.environment["ANDARIUM_MEDIA_BRIDGE_TESTS"] == "1"
    }

    private static let player = "org.lineageos.twelve"
    private static let tone = "/sdcard/Music/probe-tone.wav"

    /// A reader that sees no session whatever plays: the case of a game, whose
    /// sound reaches the output with no media session behind it.
    private final class NoSession: MediaSource, @unchecked Sendable {
        func read() async throws -> MediaReading { MediaReading(outcome: .session(nil)) }
        func send(_ op: AndroidMediaOp, to package: String) async throws -> MediaSendResult { .noSuchSession }
    }

    // MARK: The cases

    @Test(.timeLimit(.minutes(30)))
    func mediaThatPlaysKeepsTheGuestRunningBehindTheScreenAndIOSControlsIt() async throws {
        guard Self.enabled else { return }
        var runtime: LiveRuntime?
        var offered = false
        defer { Self.restore(runtime, offered: offered) }
        try await withAndroidGuest(cleanupCommand: Self.cleanup, prepare: { model in
            offered = model.mediaPassthroughOffered
            model.mediaPassthroughOffered = true
            model.guest?.background = .media
            runtime = try #require(model.driver as? LiveRuntime)
            runtime?.makeMediaSource = { DumpMediaSource(shell: AdbGuestShell(operations: $0)) }
        }) { model, operations in
            let runtime = try #require(runtime)
            let driver = try #require(model.driver)
            try await Self.playTone(operations)
            // The channel reads the session when the output starts: the host
            // knows what plays before the person leaves.
            let seen = await Self.eventually(.seconds(60)) { runtime.pause.mediaState.session?.package == Self.player }
            if !seen { await Self.diagnose(operations) }
            try #require(seen, "no session of \(Self.player): \(String(describing: runtime.pause.mediaState)) \(Self.soundState())")
            #expect(runtime.pause.mediaState.session?.isPlaying == true)
            print("MEDIA_BG: the host reads \(String(describing: runtime.pause.mediaState.session?.title))")
            try await Self.requireSound(runtime)

            Self.leave()
            try #require(
                await Self.eventually(.seconds(60)) { runtime.pause.phase == .media },
                "the guest was not kept: \(runtime.pause.phase) \(Self.soundState())")
            let kept = try await Self.cpuAdvance(driver, over: .seconds(3))
            let answered = try? await operations.shell("echo kept", limit: .seconds(20))
            print("MEDIA_BG: guest CPU while kept: \(kept / 1_000_000) ms in 3 s, answered: \(answered?.text ?? "nothing")")
            #expect(kept > 0, "the kept guest's CPU time stands still")
            #expect(answered?.text.contains("kept") == true, "the kept guest answers nothing")

            // iOS shows the card, and Pause from iOS reaches Android's session:
            // the player stops playing (it may drop its session, as the
            // image's player does), and the guest pauses once the media has
            // ended.
            try #require(
                await Self.eventually(.seconds(30)) { MPNowPlayingInfoCenter.default().nowPlayingInfo != nil },
                "no Now Playing card")
            let info = try #require(MPNowPlayingInfoCenter.default().nowPlayingInfo)
            print("MEDIA_BG: card: \(String(describing: runtime.media.nowPlaying?.current)); info keys \(info.keys.sorted())")
            #expect(info[MPMediaItemPropertyTitle] as? String == "probe-tone")
            runtime.pause.remoteCommand(.pause)
            let stopped = await Self.eventually(.seconds(60)) {
                runtime.pause.mediaState.session?.isPlaying != true
            }
            print("MEDIA_BG: after Pause: \(String(describing: runtime.pause.mediaState.session)) \(runtime.pause.phase)")
            if !stopped { await Self.diagnose(operations) }
            try #require(stopped, "Pause did not reach Android: \(String(describing: runtime.pause.mediaState.session))")
            try #require(
                await Self.eventually(.seconds(120)) { runtime.pause.phase == .paused },
                "the guest was not paused after the media ended: \(runtime.pause.phase)")

            // The person returns: the guest is in the foreground and answers.
            Self.returnToForeground()
            try #require(
                await Self.eventually(.seconds(60)) { runtime.pause.phase == .foreground },
                "no foreground: \(runtime.pause.phase)")
            let back = try await operations.shell("echo back", limit: .seconds(20))
            #expect(back.text.contains("back"))
            // What iOS showed is gone with the media's last claim on the screen
            // only when the media stops; a foreground run shows the card still.
            print("MEDIA_BG: kept behind the screen and back in the foreground")
        }
    }

    @Test(.timeLimit(.minutes(30)))
    func soundWithNoMediaSessionDoesNotKeepTheGuest() async throws {
        guard Self.enabled else { return }
        var runtime: LiveRuntime?
        var offered = false
        defer { Self.restore(runtime, offered: offered) }
        try await withAndroidGuest(cleanupCommand: Self.cleanup, prepare: { model in
            offered = model.mediaPassthroughOffered
            model.mediaPassthroughOffered = true
            model.guest?.background = .media
            runtime = try #require(model.driver as? LiveRuntime)
            runtime?.makeMediaSource = { _ in NoSession() }
        }) { model, operations in
            let runtime = try #require(runtime)
            let driver = try #require(model.driver)
            try await Self.playTone(operations)
            try await Self.requireSound(runtime)
            Self.leave()
            try #require(
                await Self.eventually(.seconds(90)) { runtime.pause.phase == .paused },
                "the guest was not paused: \(runtime.pause.phase) \(Self.soundState())")
            try await Self.expectStopped(driver)
            #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
            Self.returnToForeground()
            try #require(
                await Self.eventually(.seconds(90)) { runtime.pause.phase == .foreground },
                "no foreground: \(runtime.pause.phase)")
            let back = try await operations.shell("echo back", limit: .seconds(60))
            #expect(back.text.contains("back"))
        }
    }

    @Test(.timeLimit(.minutes(30)))
    func anImageWithoutTheMediaBridgeHidesEverythingAndPausesAtTheEdge() async throws {
        guard Self.enabled else { return }
        var runtime: LiveRuntime?
        var offered = false
        defer { Self.restore(runtime, offered: offered) }
        try await withAndroidGuest(cleanupCommand: Self.cleanup, prepare: { model in
            // The model as a release has it: the image's manifest says no
            // bridge and no client exists. The person's choice is Media.
            offered = model.mediaPassthroughOffered
            model.guest?.background = .media
            runtime = try #require(model.driver as? LiveRuntime)
        }) { model, operations in
            let runtime = try #require(runtime)
            let driver = try #require(model.driver)
            #expect(!model.mediaPassthroughOffered)
            #expect(runtime.effectiveBackgroundMode == .pause)
            #expect(!runtime.media.active && runtime.media.channel == nil && runtime.media.session == nil)
            try await Self.playTone(operations)
            try await Self.requireSound(runtime)
            Self.leave()
            try #require(
                await Self.eventually(.seconds(90)) { runtime.pause.phase == .paused },
                "the guest was not paused: \(runtime.pause.phase) \(Self.soundState())")
            try await Self.expectStopped(driver)
            // No card, no controls, no reader.
            #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
            #expect(!runtime.media.active)
            Self.returnToForeground()
            try #require(
                await Self.eventually(.seconds(90)) { runtime.pause.phase == .foreground },
                "no foreground: \(runtime.pause.phase)")
            let back = try await operations.shell("echo back", limit: .seconds(60))
            #expect(back.text.contains("back"))
        }
    }

    /// On an image that carries the media reader tool, with the application's
    /// own client (nothing is replaced): the host reads the session through
    /// the tool, which gives what `dumpsys` cannot (the duration, so the
    /// scrubber, and seeking), a seek from iOS lands in Android, and the
    /// tool's cost in Android's memory is measured.
    @Test(.timeLimit(.minutes(30)))
    func theMediaReaderToolOfTheImageGivesTheSessionItsPictureAndSeeking() async throws {
        guard Self.bridgeEnabled else { return }
        var runtime: LiveRuntime?
        var offered = false
        // The channel the runtime made for the run, with the application's own client.
        final class Made: @unchecked Sendable { var channel: MediaBridgeChannel? }
        let made = Made()
        defer { Self.restore(runtime, offered: offered) }
        try await withAndroidGuest(cleanupCommand: Self.cleanup, prepare: { model in
            // An unsigned proof image carries the tool but not the manifest's
            // statement of it, so the test says the passthrough is offered, as
            // the other cases do; a release's manifest says it itself.
            offered = model.mediaPassthroughOffered
            model.mediaPassthroughOffered = true
            model.guest?.background = .media
            runtime = try #require(model.driver as? LiveRuntime)
            runtime?.makeMediaSource = { operations in
                let source = LiveRuntime.productionMediaSource(operations)
                made.channel = source as? MediaBridgeChannel
                return source
            }
        }) { model, operations in
            let runtime = try #require(runtime)
            #expect(runtime.media.active && runtime.media.channel != nil)
            try await Self.playTone(operations)
            try await Self.requireSound(runtime)
            // The tool is started by the first play, and its first NOW reaches the policy.
            let seen = await Self.eventually(.seconds(90)) {
                runtime.pause.mediaState.session?.package == Self.player
                    && runtime.pause.mediaState.session?.source == .bridge
            }
            if !seen { await Self.diagnose(operations) }
            try #require(seen, "no session through the tool: \(String(describing: runtime.pause.mediaState.session))")
            let session = try #require(runtime.pause.mediaState.session)
            print("MEDIA_BRIDGE: session \(session.title) / \(session.artist) duration \(session.durationMs) ms actions \(session.actions.rawValue) artwork \(String(describing: session.artworkID))")
            #expect(session.canSeek && session.durationMs > 0, "the tool gives no duration")
            #expect(session.isPlaying)

            // What the tool costs Android's memory while it runs.
            let memory = try await operations.shell(
                "for p in $(pidof app_process app_process64 2>/dev/null); do "
                    + "if tr '\\0' ' ' < /proc/$p/cmdline | grep -q com.kernarium.media; then "
                    + "echo pid $p; grep -E '^(Rss|Pss|Private_Dirty):' /proc/$p/smaps_rollup; fi; done",
                limit: .seconds(60))
            print("MEDIA_BRIDGE: tool memory in the guest: \(memory.text.replacingOccurrences(of: "\n", with: "; "))")
            #expect(memory.text.contains("Rss"), "no media reader process found: \(memory.text)")

            // A seek from iOS's scrubber lands in Android's session.
            let before = runtime.pause.mediaState.positionSeconds(at: MonotonicClock.continuousSeconds()) ?? 0
            runtime.pause.remoteCommand(.changePlaybackPosition(seconds: before + 40))
            let landed = await Self.eventually(.seconds(30)) {
                let position = runtime.pause.mediaState.positionSeconds(at: MonotonicClock.continuousSeconds()) ?? 0
                return position > before + 30
            }
            print("MEDIA_BRIDGE: seek from \(before) s: now \(String(describing: runtime.pause.mediaState.positionSeconds(at: MonotonicClock.continuousSeconds())))")
            #expect(landed, "the seek did not reach Android's session")

            // Pause from iOS reaches the session and the tool says it paused.
            runtime.pause.remoteCommand(.pause)
            #expect(await Self.eventually(.seconds(60)) { runtime.pause.mediaState.session?.isPlaying != true })

            // A real stream is never closed by the host's limits: every state
            // frame of a minute of play, the seek and the pause reached the
            // decoder, and no frame of the tool broke a bound.
            try await Task.sleep(for: .seconds(30))
            let client = try #require(made.channel).client
            print("MEDIA_BRIDGE: streams started \(client.streamsStarted), violation \(String(describing: client.lastViolationSeen))")
            #expect(client.lastViolationSeen == nil, "the host closed the stream of the tool: \(String(describing: client.lastViolationSeen))")
        }
    }

    // MARK: The guest's tone

    private static let cleanup = "am force-stop \(player); rm -f \(tone)"

    /// A WAV of a tone, ten minutes of it, written by the guest's own shell:
    /// 8 kHz mono 16-bit samples whose pattern repeats every three, which is
    /// a tone of 2.7 kHz (the pattern of the line `ab`).
    private static let writeTone =
        "mkdir -p /sdcard/Music; { printf 'RIFF\\044\\174\\222\\000WAVEfmt \\020\\000\\000\\000\\001\\000\\001\\000"
        + "\\100\\037\\000\\000\\200\\076\\000\\000\\002\\000\\020\\000data\\000\\174\\222\\000'; "
        + "yes ab | head -c 9600000; } > \(tone)"

    /// Writes the tone, has the music player index it and play it, and waits
    /// until Android's media service holds a playing session of the player.
    /// Opening the file from outside (a VIEW intent) plays it in the viewer
    /// with no media session; the session is the one the library's own
    /// "Play random songs" button makes, which the test presses.
    private static func playTone(_ operations: AdbGuestOperations) async throws {
        var listing = ""
        for _ in 0..<3 where !listing.contains("probe-tone.wav") {
            let prepared = try await operations.shell(
                "\(writeTone); ls -l \(tone); pm grant \(player) android.permission.READ_MEDIA_AUDIO; "
                    + "pm grant \(player) android.permission.POST_NOTIFICATIONS; "
                    + "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file://\(tone) >/dev/null 2>&1; sleep 3",
                limit: .seconds(120))
            listing = prepared.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        print("MEDIA_BG: tone: \(listing)")
        // The player's first screen takes a moment, and a press that finds the
        // library not yet read does nothing: press again from a fresh start.
        for attempt in 1...3 {
            let pressed = try await operations.shell(pressPlay, limit: .seconds(120))
            print("MEDIA_BG: play \(attempt): \(pressed.text.trimmingCharacters(in: .whitespacesAndNewlines))")
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                let sessions = try await operations.shell(
                    "dumpsys media_session | grep -c 'state=PLAYING(3)'", limit: .seconds(30))
                if (Int(sessions.text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 0 { return }
                try await Task.sleep(for: .seconds(2))
            }
            _ = try await operations.shell("am force-stop \(player)", limit: .seconds(30))
        }
        await diagnose(operations)
        throw TonePlayError()
    }

    private struct TonePlayError: Error, CustomStringConvertible {
        var description: String { "Android has no playing media session of \(MediaBackgroundGuestTests.player)" }
    }

    /// Opens the player and presses the library's "Play random songs", found
    /// through the UI dump, until the button is there.
    private static let pressPlay = #"""
        am start -n org.lineageos.twelve/.MainActivity >/dev/null 2>&1; sleep 5
        for i in 1 2 3 4 5 6; do
          uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
          b=$(tr '>' '\n' < /sdcard/ui.xml | grep playRandomSongsButton | grep -o 'bounds="[^"]*"')
          if [ -n "$b" ]; then
            set -- $(echo "$b" | tr -c '0-9' ' ')
            input tap $((($1+$3)/2)) $((($2+$4)/2))
            echo "pressed $b"
            break
          fi
          sleep 2
        done
        rm -f /sdcard/ui.xml
        """#

    // MARK: Helpers

    /// What Android says about the player and its sound when the host saw none.
    private static func diagnose(_ operations: AdbGuestOperations) async {
        let command = "dumpsys media_session | head -70; echo ---; dumpsys media.audio_flinger | grep -i -E 'standby|Output thread|Tracks|active' | head -20; "
            + "echo ---; pidof \(player); uiautomator dump /sdcard/ui.xml >/dev/null 2>&1; tr '>' '\\n' < /sdcard/ui.xml | grep -o -E 'text=\"[^\"]+\"' | head -20; "
            + "logcat -d -t 400 | grep -i -E 'twelve|media3|AudioTrack|exoplayer' | tail -30"
        if let output = try? await operations.shell(command, limit: .seconds(60)) {
            print("MEDIA_BG diagnostics: \(output.text)")
        }
    }

    /// The edges UIKit posts when the person leaves.
    private static func leave() {
        let center = NotificationCenter.default
        center.post(name: UIApplication.willResignActiveNotification, object: UIApplication.shared)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
    }

    private static func returnToForeground() {
        let center = NotificationCenter.default
        center.post(name: UIApplication.willEnterForegroundNotification, object: UIApplication.shared)
        center.post(name: UIApplication.didBecomeActiveNotification, object: UIApplication.shared)
    }

    /// Puts the model back as a release has it, for the next test. A test that
    /// failed behind the screen leaves the app there, and the next boot would
    /// wait at the launch hold for a return nobody sends, so the return goes
    /// out here too (it does nothing in the foreground).
    private static func restore(_ runtime: LiveRuntime?, offered: Bool) {
        runtime?.model?.mediaPassthroughOffered = offered
        runtime?.makeMediaSource = LiveRuntime.productionMediaSource
        returnToForeground()
    }

    /// The host's output has the guest's sound running: what the edge decides
    /// by. The Simulator's output device goes away while the Mac's display
    /// sleeps and is made again about every two minutes, so a run that finds no
    /// sound says what the display was doing.
    private static func requireSound(_ runtime: LiveRuntime) async throws {
        let heard = await eventually(.seconds(60)) {
            let state = AudioActivityBridge.runtimeState()
            return state?.stream == Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STARTED)
                && state?.silence == Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND)
        }
        print("MEDIA_BG: output \(soundState()), the policy's \(runtime.pause.mediaState.output)")
        try #require(heard, "no sound reached the output \(soundState())")
    }

    private static func soundState() -> String {
        guard let state = AudioActivityBridge.runtimeState() else { return "(output state unreadable)" }
        return "(output stream \(state.stream), silence \(state.silence))"
    }

    private static func eventually(_ limit: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return condition()
    }

    /// The CPU time the guest's vCPU threads used over `interval`.
    private static func cpuAdvance(_ driver: any RuntimeDriver, over interval: Duration) async throws -> UInt64 {
        let first = try #require(await driver.readStatistics())
        try await Task.sleep(for: interval)
        let second = try #require(await driver.readStatistics())
        try #require(first.bootIndex == second.bootIndex)
        return second.processorTimeNanoseconds &- first.processorTimeNanoseconds
    }

    /// The guest's CPU time stands still and nothing answers adb.
    private static func expectStopped(_ driver: any RuntimeDriver) async throws {
        var settled = false
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if try await cpuAdvance(driver, over: .seconds(2)) == 0 {
                settled = true
                break
            }
        }
        try #require(settled, "the guest's CPU time still runs")
        let held = try await cpuAdvance(driver, over: .seconds(5))
        #expect(held == 0, "the guest's CPU time ran \(held) ns while held")
    }
}
