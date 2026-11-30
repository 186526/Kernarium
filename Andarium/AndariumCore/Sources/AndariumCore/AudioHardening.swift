// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Android 17's playback hardening mutes an app's player a few seconds after
/// the app leaves the front, unless one of the app's foreground services may
/// control audio. Android refuses such a service to an app it started in the
/// background at boot, and the guest's apps are all out of front whenever the
/// application keeps the guest running behind the screen (the Keep media
/// playing mode turns Android's screen off): such a player goes silent. The
/// application turns the hardening off for all guest apps with the shell's own
/// command (the shell holds the permission it needs), once at each Android
/// boot: the override lives in Android's memory, so a restart loses it. The
/// enforcement level is fixed when a track is made, so the command goes out as
/// soon as the shell answers.
public enum AudioHardening {
    /// Run in the guest's shell.
    public static let disableCommand = "cmd audio set-hardening disable"

    /// What the shell's command prints as it calls Android.
    static let appliedLine = "setHardeningOverride(HARDENING_DISABLE)"

    /// How one command came out.
    public enum Answer: Equatable, Sendable {
        /// Android's hardening is off for the boot.
        case off
        /// It is on. `reason` says what the guest answered, on one line.
        case stays(reason: String)
    }

    /// The reading of the command's answer: success is the line the command
    /// prints as it calls Android, an exit status of zero and no exception. A
    /// refusal prints its exception, a bad word prints `Error:` and exits
    /// non-zero, and no output at all is no answer.
    public static func answer(_ output: GuestShellOutput?) -> Answer {
        guard let output else { return .stays(reason: "no answer") }
        let text = output.text
        if output.exitCode == 0, text.contains(appliedLine), !text.contains("Exception") { return .off }
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.contains(appliedLine) }
        let said = line.map { String($0.prefix(160)) } ?? "no text"
        return .stays(reason: "exit \(output.exitCode.map(String.init) ?? "none"), \(said)")
    }
}

/// Turns the guest's audio hardening off once in each Android boot of a run
/// (`AudioHardening`). The first report of a boot's completion begins the work:
/// the command goes out at once and, while it fails or is not answered (the
/// shell is not up yet, or the guest refused it), again every `quickRetry` for
/// the first `quickWindow` and every `slowRetry` after it, until one succeeds
/// or `bound` of the guest's running time has passed since the boot completed.
/// One success ends the boot's work, whatever else reports its completion. A
/// guest that restarts inside the run asks again at its next boot, whether this
/// one succeeded, gave up or was cut off.
public final class AudioHardeningOff: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        /// The boot under way has not completed yet, or was cut off.
        case waiting
        /// The command is being tried.
        case running
        /// The command succeeded in this boot.
        case off
        /// `bound` passed without a success in this boot.
        case gaveUp
        /// The run ended: no more attempts.
        case stopped
    }

    /// How long one command may take, in the guest's running time.
    public static let commandLimit = Duration.seconds(10)
    /// The wait between two attempts in the first minute after the boot
    /// completed, and after it.
    public static let quickRetry = Duration.seconds(2)
    public static let quickWindow = Duration.seconds(60)
    public static let slowRetry = Duration.seconds(10)
    /// How long a boot is tried for after it completed, in the guest's running
    /// time.
    public static let bound = Duration.seconds(600)

    private let shell: @Sendable (String, Duration) async throws -> GuestShellOutput
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let report: @Sendable (String) -> Void

    private let lock = NSLock()
    private var current = Phase.waiting
    private var task: Task<Void, Never>?
    /// Tells the attempts of a boot from those of the one that replaced it.
    private var generation = 0
    private var started = 0
    /// What the boot under way has tried so far: the attempts made and what the
    /// guest last answered, for the line a cut-off boot leaves.
    private var attemptsMade = 0
    private var lastReason: String?

    /// `shell` runs a command in the guest's shell; `now` is the guest's
    /// running clock (`GuestRunClock`), `sleep` waits between two attempts and
    /// `report` is the console.
    public init(
        shell: @escaping @Sendable (String, Duration) async throws -> GuestShellOutput,
        now: @escaping @Sendable () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        report: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        self.shell = shell
        self.now = now
        self.sleep = sleep
        self.report = report
    }

    public var phase: Phase { lock.withLock { current } }

    /// How many boots have begun their attempts in this run.
    public var boots: Int { lock.withLock { started } }

    /// Android reported its boot done. The first report of a boot begins the
    /// attempts; a later one, while they run or after they ended, does nothing.
    public func guestBooted() {
        lock.withLock {
            guard current == .waiting else { return }
            current = .running
            started += 1
            generation += 1
            attemptsMade = 0
            lastReason = nil
            let mine = generation
            task = Task.detached(priority: .utility) { [self] in await attempts(generation: mine) }
        }
    }

    /// The guest restarts inside the run: an attempt in flight is cut off, and
    /// the next boot begins its own.
    public func guestRestarting() {
        let line = lock.withLock { () -> String? in
            switch current {
            case .running:
                let line = cutOffLine()
                task?.cancel()
                task = nil
                generation += 1
                current = .waiting
                return line
            case .off, .gaveUp:
                current = .waiting
                return nil
            case .waiting, .stopped:
                return nil
            }
        }
        if let line { report(line) }
    }

    /// The run is over, and so are the attempts.
    public func runEnded() {
        let line = lock.withLock { () -> String? in
            let line = current == .running ? cutOffLine() : nil
            task?.cancel()
            task = nil
            generation += 1
            current = .stopped
            return line
        }
        if let line { report(line) }
    }

    /// What a boot that ended before its attempts did says, if the guest had
    /// answered: the lock is held.
    private func cutOffLine() -> String? {
        guard let lastReason else { return nil }
        return "Andarium: the guest's audio hardening stays on, the boot ended after \(Self.tries(attemptsMade)): \(lastReason)"
    }

    private func attempts(generation mine: Int) async {
        let began = now()
        var count = 0
        while true {
            if Task.isCancelled { return }
            count += 1
            let output: GuestShellOutput?
            do {
                output = try await shell(AudioHardening.disableCommand, Self.commandLimit)
            } catch {
                if Task.isCancelled { return }
                output = nil
            }
            if Task.isCancelled { return }
            let elapsed = now() - began
            switch AudioHardening.answer(output) {
            case .off:
                finish(generation: mine, phase: .off, attempts: count, after: elapsed, reason: nil)
                return
            case let .stays(reason):
                let standing = lock.withLock { () -> Bool in
                    guard generation == mine, current == .running else { return false }
                    attemptsMade = count
                    lastReason = reason
                    return true
                }
                guard standing else { return }
                if elapsed >= Self.bound {
                    finish(generation: mine, phase: .gaveUp, attempts: count, after: elapsed, reason: reason)
                    return
                }
            }
            do {
                try await sleep(elapsed < Self.quickWindow ? Self.quickRetry : Self.slowRetry)
            } catch {
                return
            }
        }
    }

    private func finish(generation mine: Int, phase: Phase, attempts: Int, after: Duration, reason: String?) {
        let standing = lock.withLock { () -> Bool in
            guard generation == mine, current == .running else { return false }
            current = phase
            task = nil
            return true
        }
        guard standing else { return }
        let seconds = Self.seconds(after)
        if let reason {
            report("Andarium: the guest's audio hardening stays on after \(Self.tries(attempts)) in \(seconds) s: \(reason)")
        } else {
            report("Andarium: the guest's audio hardening is off, \(seconds) s after boot completion"
                + (attempts > 1 ? " (attempt \(attempts))" : ""))
        }
    }

    private static func tries(_ count: Int) -> String {
        count == 1 ? "1 attempt" : "\(count) attempts"
    }

    private static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.1f", Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }
}
