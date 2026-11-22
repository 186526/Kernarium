// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct SideKeysFadeTests {
    @Test func idleKeysFadeToTheSettingAndKeysInUseStayWhole() {
        let fade = SideKeysFade()
        #expect(!fade.keepsKeysOpaque)
        #expect(fade.opacity(idle: true, idleOpacity: 0.3) == 0.3)
        #expect(fade.opacity(idle: false, idleOpacity: 0.3) == 1)
    }

    /// Each of the person's settings alone keeps the keys opaque, idle or not,
    /// and one of them going off lets the keys fade again.
    @Test func eachAccessibilitySettingAloneKeepsTheKeysOpaque() {
        let settings: [WritableKeyPath<SideKeysFade, Bool>] = [
            \.voiceOver, \.switchControl, \.reduceTransparency, \.increasedContrast,
        ]
        for setting in settings {
            var fade = SideKeysFade()
            fade[keyPath: setting] = true
            #expect(fade.keepsKeysOpaque, "\(setting)")
            #expect(fade.opacity(idle: true, idleOpacity: 0) == 1, "\(setting)")
            fade[keyPath: setting] = false
            #expect(fade.opacity(idle: true, idleOpacity: 0) == 0, "\(setting)")
        }
    }

    @Test func theOpacityStaysWithinWhatTheSettingAllows() {
        let fade = SideKeysFade()
        #expect(fade.opacity(idle: true, idleOpacity: -2) == SideKeysPreference.minimumIdleOpacity)
        #expect(fade.opacity(idle: true, idleOpacity: 7) == 1)
        #expect(fade.opacity(idle: true, idleOpacity: .nan) == 1)
    }
}
