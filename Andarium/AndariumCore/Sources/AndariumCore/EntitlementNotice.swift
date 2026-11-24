// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What Home and Welcome say when this installation of Andarium was signed
/// without Increased Memory Limit or Extended Virtual Addressing
/// (`MemoryEntitlements`): which one is missing, what it costs, and where the
/// way to a signature that has it is written. Start stays possible, so the
/// card is only a notice and has no way to put it away. The capability names
/// are Apple's, inserted as constants and never translated.
public enum EntitlementNotice: Equatable, Sendable {
    case increasedMemoryLimit
    case extendedVirtualAddressing
    case both

    /// The notice for what is missing, or none: unknown, not applicable and
    /// present add nothing, so an installation that cannot be judged, the
    /// Simulator and a Mac show nothing.
    public static func showing(_ entitlements: MemoryEntitlements) -> EntitlementNotice? {
        switch (entitlements.missing.contains(.increasedMemoryLimit),
            entitlements.missing.contains(.extendedVirtualAddressing))
        {
        case (true, true): .both
        case (true, false): .increasedMemoryLimit
        case (false, true): .extendedVirtualAddressing
        case (false, false): nil
        }
    }

    /// The page of the project's wiki about sideloading, which the button
    /// opens.
    public static let guideURL = URL(string: "https://github.com/imxieyi/Kernarium/wiki/Sideloading")!

    public static var buttonLabel: String { String(localized: "How to fix", bundle: .module) }
    public static var buttonHint: String { String(localized: "Opens the sideloading notes on GitHub.", bundle: .module) }

    public var title: String {
        switch self {
        case .increasedMemoryLimit:
            String(localized: "Installed without \(MemoryCapability.increasedMemoryLimit.name)", bundle: .module)
        case .extendedVirtualAddressing:
            String(localized: "Installed without \(MemoryCapability.extendedVirtualAddressing.name)", bundle: .module)
        case .both:
            String(localized: "Installed without two memory capabilities", bundle: .module)
        }
    }

    /// The effect and the way out, on the kind of device it is (`deviceName`
    /// is "iPhone" or "iPad"). No figure of memory: the System sheet shows
    /// the range this installation offers.
    public func text(deviceName: String) -> String {
        switch self {
        case .increasedMemoryLimit:
            String(
                localized: "iOS gives this copy of Andarium less memory on this \(deviceName), so Android gets less memory and iOS may close Andarium while the virtual machine runs. Reinstalling with a tool that keeps \(MemoryCapability.increasedMemoryLimit.name) fixes this.",
                bundle: .module)
        case .extendedVirtualAddressing:
            String(
                localized: "This copy of Andarium has little address space on this \(deviceName), so the virtual machine can have only a little memory. \(MemoryCapability.extendedVirtualAddressing.name) needs a paid Apple developer account.",
                bundle: .module)
        case .both:
            String(
                localized: "This copy of Andarium lacks \(MemoryCapability.increasedMemoryLimit.name) and \(MemoryCapability.extendedVirtualAddressing.name). On this \(deviceName) the virtual machine can have only a little memory, and iOS may close Andarium while it runs. Reinstalling with a paid Apple developer account fixes both.",
                bundle: .module)
        }
    }
}

/// The bug report's one line about what this installation was signed with:
/// each capability and its status, in English whatever the interface language.
/// The same words end the feedback mail's information block.
public enum EntitlementReport {
    /// The entry's name in the report's archive.
    public static let name = "andarium/entitlements.txt"

    public static func entry(_ entitlements: MemoryEntitlements) -> BugReportArchive.Entry {
        .init(name: name, data: Data(text(entitlements).utf8))
    }

    public static func text(_ entitlements: MemoryEntitlements) -> String {
        entitlements.reportLine + "\n"
    }
}
