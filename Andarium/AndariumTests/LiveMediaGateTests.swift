// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import GuestHostCore
import Testing
import UIKit
@testable import Andarium

/// The runtime's media passthrough is gated on the image: on one that cannot
/// pass Android's media through nothing of it exists (no reader, no card, no
/// commands), whatever the person chose; on one that can, a run makes them and
/// the run's end takes them away. The observers of iOS's calls and route
/// changes and of the guest's sound are not part of the passthrough: every run
/// has them, so that a call pauses a guest kept for a window or a task on any
/// image, and sound keeps a window at full speed.
@MainActor @Suite(.serialized)
struct LiveMediaGateTests {
    private struct Rig {
        let model: AppModel
        let runtime: LiveRuntime
    }

    private final class NeverRead: MediaSource, @unchecked Sendable {
        func read() async throws -> MediaReading { MediaReading(outcome: .session(nil)) }
        func send(_ op: AndroidMediaOp, to package: String) async throws -> MediaSendResult { .sent }
    }

    /// An application model on a real runtime over empty storage.
    private func rig(background: BackgroundMode = .media) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let systemDirectory = try #require(Bundle.main.resourceURL).appendingPathComponent(SystemFolder.name)
        let release = try SystemFolder.release(in: systemDirectory)
        let storage = TwoDiskStorage(
            locations: GuestLocations(directory: directory), release: release.identity, releaseDirectory: systemDirectory)
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 41_000_000_000)
        var guest = Guest.fresh(on: host)
        guest.background = background
        let model = AppModel(
            guest: guest, host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux", architecture: "arm64", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        model.launchApplied = true
        let runtime = LiveRuntime(
            model: model, storage: storage, marker: PauseMarker(url: directory.appendingPathComponent("pause.json")))
        model.driver = runtime
        return Rig(model: model, runtime: runtime)
    }

    @Test func anImageWithoutTheMediaBridgeMakesNothingWhateverThePersonChose() throws {
        let rig = try rig(background: .media)
        var asked = 0
        rig.runtime.makeMediaSource = { _ in
            asked += 1
            return NeverRead()
        }
        #expect(!rig.model.mediaPassthroughOffered)
        #expect(rig.runtime.effectiveBackgroundMode == .pause)
        rig.runtime.beginMedia()
        #expect(asked == 0)
        #expect(!rig.runtime.media.active)
        #expect(rig.runtime.media.channel == nil)
        #expect(rig.runtime.media.nowPlaying == nil)
        // The calls, the route and the sound are heard all the same, once for
        // the run.
        let heard = try #require(rig.runtime.media.session)
        let sound = try #require(rig.runtime.media.audio)
        rig.runtime.beginMedia()
        #expect(rig.runtime.media.session === heard)
        #expect(rig.runtime.media.audio === sound)
        // Nothing of the passthrough to take away; the observers go with the run.
        rig.runtime.endMedia()
        #expect(!rig.runtime.media.active)
        #expect(rig.runtime.media.session == nil && rig.runtime.media.audio == nil)
    }

    @Test func theSoundOfAGuestWithNoReaderReachesThePolicyAndRestartsWithTheGuest() throws {
        let rig = try rig(background: .pictureInPicture)
        var state: (stream: Int32, silence: Int32)? = (
            Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED), Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND))
        rig.runtime.media.audioState = { state }
        rig.runtime.pause.guestDidStart()
        rig.runtime.beginMedia()
        #expect(!rig.runtime.media.active && rig.runtime.media.audio != nil)
        #expect(rig.runtime.pause.mediaState.output.stream == .idle)
        state = (Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STARTED), Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND))
        rig.runtime.media.audio?.sync()
        #expect(rig.runtime.pause.mediaState.output.stream == .running)
        // The new kernel starts with nothing of what the old one's output was:
        // the policy forgets it, and hears the output's state as it is.
        state = (Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED), Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND))
        rig.runtime.guestRestartedMedia()
        #expect(rig.runtime.pause.mediaState.output.stream == .idle)
        rig.runtime.endMedia()
        #expect(rig.runtime.media.audio == nil)
    }

    @Test func anImageThatPassesMediaThroughMakesTheReaderTheObserversAndTheCard() throws {
        let rig = try rig(background: .media)
        rig.model.mediaPassthroughOffered = true
        rig.runtime.makeMediaSource = { _ in NeverRead() }
        #expect(rig.runtime.effectiveBackgroundMode == .media)
        rig.runtime.beginMedia()
        #expect(rig.runtime.media.active)
        #expect(rig.runtime.media.channel != nil && rig.runtime.media.audio != nil)
        #expect(rig.runtime.media.session != nil && rig.runtime.media.nowPlaying != nil)
        // A second begin does not make a second set.
        let channel = rig.runtime.media.channel
        rig.runtime.beginMedia()
        #expect(rig.runtime.media.channel === channel)
        rig.runtime.endMedia()
        #expect(!rig.runtime.media.active)
        #expect(rig.runtime.media.channel == nil && rig.runtime.media.audio == nil && rig.runtime.media.session == nil)
    }

    @Test func aPersonWhoChosePauseGetsPauseOnAnImageThatCouldDoMore() throws {
        let rig = try rig(background: .pause)
        rig.model.mediaPassthroughOffered = true
        #expect(rig.runtime.effectiveBackgroundMode == .pause)
    }

    @Test func aModeTheDeviceDoesNotOfferIsInForceAsPause() throws {
        let rig = try rig(background: .pictureInPicture)
        rig.model.mediaPassthroughOffered = true
        #expect(rig.runtime.effectiveBackgroundMode == .pause)
    }
}
