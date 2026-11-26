// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Whether this build has Bluetooth for the guest: the `ANDARIUM_BLUETOOTH`
/// condition, which only a Debug build sets until a release carries it. The
/// row, the model and the words exist in every build (so every build extracts
/// the same strings); only the row's presence follows this.
enum BluetoothFeature {
    static let compiledIn: Bool = {
        #if ANDARIUM_BLUETOOTH
        true
        #else
        false
        #endif
    }()
}

/// What the system says about Andarium's use of the device's Bluetooth, and the
/// one call that can ask. The device application reads iOS; a test gives its
/// own.
@MainActor
protocol BluetoothAccessSource {
    /// The access now: `unavailable` when the device has no Bluetooth to
    /// share. Reading it never shows a prompt and never creates a manager.
    var access: BluetoothAccess { get }
    /// Asks the person, which iOS does only while they have not answered
    /// before; otherwise it answers with what they said.
    func request(_ answered: @escaping @MainActor @Sendable (BluetoothAccess) -> Void)
}

/// The Bluetooth setting's conversation with the system: turning it on asks
/// iOS at once, the first time; an answer, or access the person gave or took
/// away in Settings, goes to the model, which keeps the switch. Nothing tells
/// the guest: Bluetooth is read once, when the guest starts.
@MainActor
final class BluetoothController {
    private weak var model: AppModel?
    private let source: any BluetoothAccessSource

    init(model: AppModel, source: any BluetoothAccessSource) {
        self.model = model
        self.source = source
        model.bluetoothAccess = source.access
    }

    /// The switch changed, and the model has stored the choice.
    func setOn(_ on: Bool) {
        let access = source.access
        model?.bluetoothAccessChanged(access)
        guard on, access == .notDetermined else { return }
        source.request { [weak self] answer in self?.model?.bluetoothAccessChanged(answer) }
    }

    /// Looks at the permission again: at launch, whenever Andarium becomes
    /// active (the person may have changed it in Settings) and as a start
    /// reads it.
    func refresh() {
        model?.bluetoothAccessChanged(source.access)
    }
}
