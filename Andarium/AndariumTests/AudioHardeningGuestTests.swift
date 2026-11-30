// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// Android's background playback hardening on a real guest. Runs alone with
/// ANDARIUM_AUDIO_HARDENING_TESTS=1 and ANDARIUM_GUEST_INSTANCE=audio-hardening, on a Mac
/// (Designed for iPad), an iPad or the Simulator, with an isolated guest. The application turns
/// the hardening off for every guest app at each Android boot (`AudioHardeningOff`); the test
/// needs no player: once the boot has completed, the guest's audio service says it holds the
/// override (`mHardeningOverride=1`, DISABLE), and still says so half a minute later. It reads
/// the guest through the shell the application uses and nothing of the application's own state,
/// so the same row on a build without the change reads 0 and fails.
///
/// The test prints the readings on AUDIO_HARDENING lines.
@MainActor
struct AudioHardeningGuestTests {
    private static let name = "audio-hardening"
    private static let read = "dumpsys audio | grep mHardeningOverride"

    private func reading(_ operations: AdbGuestOperations) async throws -> String {
        let result = try await operations.shell(Self.read, limit: .seconds(15))
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test(.timeLimit(.minutes(25)))
    func theGuestsAudioHardeningIsOffOnceTheBootHasCompleted() async throws {
        guard ProcessInfo.processInfo.environment["ANDARIUM_AUDIO_HARDENING_TESTS"] == "1" else { return }
        try #require(ProcessInfo.processInfo.environment["ANDARIUM_GUEST_INSTANCE"] == Self.name)
        try await withAndroidGuest { _, operations in
            // The fixture returns once the guest reports its boot done; the application's command goes out as soon
            // as its shell answers, which may be a moment later.
            var said = try await reading(operations)
            print("AUDIO_HARDENING: at boot completion: \(said)")
            let deadline = ContinuousClock.now + .seconds(60)
            while said != "mHardeningOverride=1", ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(2))
                said = try await reading(operations)
            }
            print("AUDIO_HARDENING: after the application's command: \(said)")
            #expect(said == "mHardeningOverride=1", "the guest's hardening is not off: \(said)")
            // It stays off: the override lives in Android's memory for the boot.
            try await Task.sleep(for: .seconds(30))
            let later = try await reading(operations)
            print("AUDIO_HARDENING: 30 s later: \(later)")
            #expect(later == "mHardeningOverride=1", "the override did not last: \(later)")
        }
    }
}
