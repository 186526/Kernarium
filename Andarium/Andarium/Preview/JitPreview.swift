// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

extension AppModel {
    /// Plays one of the JIT's states, as the preview has no runtime to reach
    /// it: the process's status is set to where that state is read from.
    func playJit(_ state: JitStatus.State) {
        let shape = JitShape(memoryMiB: guest?.memoryMiB ?? 4096, processorCount: guest?.cores ?? 4)
        jit.debuggerAttached = false
        previewJitFits = true
        switch state {
        case .off: jit.region = .unprepared
        case .preparing: jit.region = .preparing(shape)
        case .active: jit.region = .prepared
        case .needsReopen:
            jit.region = .prepared
            previewJitFits = false
        case .failed: jit.region = .failed
        }
    }
}
