// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct BackgroundModeTests {
    @Test func theDefaultKeepsMediaPlaying() {
        #expect(BackgroundMode.default == .media)
        #expect(Guest(cores: 2, memoryMiB: 1536, capacityGiB: 8).background == .media)
        #expect(BackgroundMode.allCases == [.pause, .media, .pictureInPicture, .keepRunning])
    }

    @Test func onlyPauseShowsNoMedia() {
        #expect(!BackgroundMode.pause.passesMediaThrough)
        #expect(BackgroundMode.allCases.filter(\.passesMediaThrough) == [.media, .pictureInPicture, .keepRunning])
    }

    @Test func eachModeRoundTripsThroughAGuest() throws {
        for mode in BackgroundMode.allCases {
            var guest = Guest(cores: 2, memoryMiB: 1536, capacityGiB: 8)
            guest.background = mode
            let decoded = try JSONDecoder().decode(Guest.self, from: JSONEncoder().encode(guest))
            #expect(decoded.background == mode)
            #expect(decoded == guest)
        }
    }

    private func guest(withBackground value: String?) throws -> Guest {
        let field = value.map { ",\"background\":\($0)" } ?? ""
        let json = """
            {"cores":2,"memoryMiB":1536,"capacityGiB":8,"microphone":false,"includeInBackups":false\(field)}
            """
        return try JSONDecoder().decode(Guest.self, from: Data(json.utf8))
    }

    @Test func aGuestStoredBeforeTheChoiceKeepsMediaPlaying() throws {
        #expect(try guest(withBackground: nil).background == .media)
        #expect(try guest(withBackground: "null").background == .media)
    }

    @Test func aStoredValueOfTheWrongKindTakesTheDefault() throws {
        for wrong in ["7", "-1", "true", "1.5", "[]", "{}", "[\"pause\"]", "{\"pause\":1}", "\"\"", "\"Pause\"", "\"bogus\"",
                      "\"keepRunning \"", "\"pictureinpicture\""] {
            #expect(try guest(withBackground: wrong).background == .media, "\(wrong)")
        }
    }

    @Test func aStoredModeIsRead() throws {
        #expect(try guest(withBackground: "\"pause\"").background == .pause)
        #expect(try guest(withBackground: "\"keepRunning\"").background == .keepRunning)
        #expect(try guest(withBackground: "\"pictureInPicture\"").background == .pictureInPicture)
    }

    @Test func aWrongValueDoesNotSpoilTheRestOfTheGuest() throws {
        let loaded = try guest(withBackground: "{\"x\":[1,2]}")
        #expect(loaded.cores == 2 && loaded.memoryMiB == 1536 && loaded.capacityGiB == 8)
    }

    @Test func eraseAndFactoryResetKeepTheChoice() {
        var lifecycle = Lifecycle(guest: Guest(cores: 2, memoryMiB: 1536, capacityGiB: 8, background: .pause))
        lifecycle.factoryReset()
        #expect(lifecycle.guest?.background == .pause)
        lifecycle.erase()
        #expect(lifecycle.guest == nil)
    }
}
