// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// What Home offers as a background mode and what is in force: the media
/// passthrough is on only where the image has the reader tool and the
/// application has its client.
struct BackgroundOfferTests {
    private let manifest = """
        {
          "android": { "major": 17, "build_id": "CP2A.260605.016", "security_patch": "2026-10-01" },
          "kernel": { "page_size": 4096, "release": "6.18.54-g4bcc3653b86a" },
          "product_family": "lineage-24-mainline-6.18-4k",
          "release_id": "20261031-los24-r4"
        }
        """

    private func info(bridge: String?) throws -> SystemInfo {
        let text = bridge.map {
            manifest.replacingOccurrences(of: "\"major\": 17,", with: "\"major\": 17, \"media_bridge\": \($0),")
        } ?? manifest
        return try SystemInfo(manifest: Data(text.utf8), appVersion: "1")
    }

    @Test func aManifestWithoutTheFieldHasNoBridge() throws {
        #expect(try info(bridge: nil).mediaBridge == nil)
    }

    @Test func theFieldIsAProtocolVersionFromOneToNine() throws {
        #expect(try info(bridge: "1").mediaBridge == 1)
        #expect(try info(bridge: "9").mediaBridge == 9)
        for odd in ["0", "10", "-1", "1.5", "true", "false", "\"1\"", "null", "[1]", "{}"] {
            #expect(try info(bridge: odd).mediaBridge == nil, "\(odd)")
        }
    }

    @Test func noPassthroughOnAnImageWithoutTheBridge() throws {
        // The image of today: nothing is offered, whatever the client speaks.
        #expect(!MediaPassthrough.isOffered(imageBridge: nil, clientVersions: 1...1))
        #expect(!MediaPassthrough.isOffered(system: try info(bridge: nil)))
    }

    @Test func noPassthroughWithoutAClientForTheImagesVersion() {
        #expect(!MediaPassthrough.isOffered(imageBridge: 1, clientVersions: nil))
        #expect(!MediaPassthrough.isOffered(imageBridge: 2, clientVersions: 1...1))
        #expect(MediaPassthrough.isOffered(imageBridge: 1, clientVersions: 1...1))
        #expect(MediaPassthrough.isOffered(imageBridge: 2, clientVersions: 1...3))
    }

    @Test func thisBuildSpeaksTheToolsProtocolSoAnImageThatHasItIsPassedThrough() throws {
        #expect(MediaPassthrough.clientVersions == MediaBridgeProtocol.versions)
        #expect(MediaPassthrough.clientVersions == 1...1)
        #expect(MediaPassthrough.isOffered(system: try info(bridge: "1")))
        // The image of today, and one whose tool speaks a version this build does not.
        #expect(!MediaPassthrough.isOffered(system: try info(bridge: nil)))
        #expect(!MediaPassthrough.isOffered(system: try info(bridge: "2")))
    }

    @Test func pauseIsOfferedEverywhereAndMediaWhereItIsPassedThrough() {
        #expect(BackgroundModeOffer(mediaPassthrough: false).modes == [.pause])
        #expect(BackgroundModeOffer(mediaPassthrough: true).modes == [.pause, .media])
    }

    @Test func theRowShowsOnlyWhereThereIsAChoice() {
        #expect(!BackgroundModeOffer(mediaPassthrough: false).isChoice)
        #expect(BackgroundModeOffer(mediaPassthrough: true).isChoice)
    }

    @Test func aStoredChoiceThatDoesNotWorkIsPauseAndIsKept() {
        let without = BackgroundModeOffer(mediaPassthrough: false)
        let with = BackgroundModeOffer(mediaPassthrough: true)
        // The default choice of a guest, on an image that cannot keep media.
        #expect(Guest(cores: 2, memoryMiB: 1536, capacityGiB: 8).background == .media)
        for stored in BackgroundMode.allCases {
            #expect(without.effective(stored) == .pause)
        }
        #expect(with.effective(.media) == .media)
        #expect(with.effective(.pause) == .pause)
        // Not offered yet: in force as Pause until their step lands.
        #expect(with.effective(.pictureInPicture) == .pause)
        #expect(with.effective(.keepRunning) == .pause)
    }
}
