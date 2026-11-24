// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

private final class Anchor {}

/// The card's words in each language, looked up by language so the result does
/// not depend on the machine the tests run on.
private enum Say {
    static let languages = ["en", "ja", "zh-Hans", "zh-Hant"]

    static let resources: URL = Bundle(for: Anchor.self).bundleURL
        .deletingLastPathComponent().appendingPathComponent("AndariumCore_AndariumCore.bundle")

    private static func resource(_ value: String.LocalizationValue, in language: String) -> String {
        String(localized: LocalizedStringResource(
            value, locale: Locale(identifier: language), bundle: .atURL(resources)))
    }

    static func title(_ notice: EntitlementNotice, in language: String) -> String {
        let iml = MemoryCapability.increasedMemoryLimit.name
        let eva = MemoryCapability.extendedVirtualAddressing.name
        return switch notice {
        case .increasedMemoryLimit: resource("Installed without \(iml)", in: language)
        case .extendedVirtualAddressing: resource("Installed without \(eva)", in: language)
        case .both: resource("Installed without two memory capabilities", in: language)
        }
    }

    static func text(_ notice: EntitlementNotice, device: String, in language: String) -> String {
        let iml = MemoryCapability.increasedMemoryLimit.name
        let eva = MemoryCapability.extendedVirtualAddressing.name
        return switch notice {
        case .increasedMemoryLimit:
            resource(
                "iOS gives this copy of Andarium less memory on this \(device), so Android gets less memory and iOS may close Andarium while the virtual machine runs. Reinstalling with a tool that keeps \(iml) fixes this.",
                in: language)
        case .extendedVirtualAddressing:
            resource(
                "This copy of Andarium has little address space on this \(device), so the virtual machine can have only a little memory. \(eva) needs a paid Apple developer account.",
                in: language)
        case .both:
            resource(
                "This copy of Andarium lacks \(iml) and \(eva). On this \(device) the virtual machine can have only a little memory, and iOS may close Andarium while it runs. Reinstalling with a paid Apple developer account fixes both.",
                in: language)
        }
    }

    static func label(in language: String) -> String { resource("How to fix", in: language) }
    static func hint(in language: String) -> String { resource("Opens the sideloading notes on GitHub.", in: language) }
}

struct EntitlementNoticeTests {
    private static let statuses: [EntitlementStatus] = [.notApplicable, .present, .missing, .unknown]

    @Test func everyPairOfStatusesShowsTheNoticeOfWhatIsMissingAndNothingElse() {
        for memory in Self.statuses {
            for space in Self.statuses {
                let shown = EntitlementNotice.showing(
                    MemoryEntitlements(increasedMemoryLimit: memory, extendedVirtualAddressing: space))
                switch (memory == .missing, space == .missing) {
                case (true, true): #expect(shown == .both)
                case (true, false): #expect(shown == .increasedMemoryLimit)
                case (false, true): #expect(shown == .extendedVirtualAddressing)
                case (false, false): #expect(shown == nil, "\(memory) and \(space) show a notice")
                }
            }
        }
    }

    @Test func aSimulatorAndAMacShowNothing() {
        #expect(EntitlementNotice.showing(.notApplicable) == nil)
    }

    @Test func anInstallationThatCannotBeJudgedShowsNothing() {
        let unknown = MemoryEntitlements(increasedMemoryLimit: .unknown, extendedVirtualAddressing: .unknown)
        #expect(EntitlementNotice.showing(unknown) == nil)
    }

    @Test(arguments: Say.languages)
    func theNamesAreAppleSVerbatimInEveryLanguage(language: String) {
        let iml = MemoryCapability.increasedMemoryLimit.name
        let eva = MemoryCapability.extendedVirtualAddressing.name
        #expect(Say.title(.increasedMemoryLimit, in: language).contains(iml))
        #expect(Say.title(.extendedVirtualAddressing, in: language).contains(eva))
        #expect(Say.text(.increasedMemoryLimit, device: "iPhone", in: language).contains(iml))
        #expect(Say.text(.extendedVirtualAddressing, device: "iPhone", in: language).contains(eva))
        let both = Say.text(.both, device: "iPad", in: language)
        #expect(both.contains(iml) && both.contains(eva))
    }

    @Test(arguments: Say.languages)
    func theTextNamesTheDeviceAndNoFigureOfMemory(language: String) {
        for notice in [EntitlementNotice.increasedMemoryLimit, .extendedVirtualAddressing, .both] {
            let text = Say.text(notice, device: "iPad", in: language)
            #expect(text.contains("iPad"), "\(notice) does not name the device in \(language)")
            #expect(!text.contains("GiB") && !text.contains("MiB"), "\(notice) names a size in \(language)")
        }
    }

    @Test func theEnglishWordsAreTheCodesOwn() {
        #expect(Say.title(.both, in: "en") == EntitlementNotice.both.title)
        #expect(Say.title(.increasedMemoryLimit, in: "en") == "Installed without Increased Memory Limit")
        #expect(Say.title(.extendedVirtualAddressing, in: "en") == "Installed without Extended Virtual Addressing")
        for notice in [EntitlementNotice.increasedMemoryLimit, .extendedVirtualAddressing, .both] {
            #expect(Say.text(notice, device: "iPhone", in: "en") == notice.text(deviceName: "iPhone"))
        }
        #expect(Say.label(in: "en") == EntitlementNotice.buttonLabel)
        #expect(Say.hint(in: "en") == EntitlementNotice.buttonHint)
    }

    @Test func theWordsSayVirtualMachineNeverGuestOrVM() {
        for notice in [EntitlementNotice.increasedMemoryLimit, .extendedVirtualAddressing, .both] {
            let text = notice.text(deviceName: "iPhone")
            #expect(!text.localizedCaseInsensitiveContains("guest"))
            #expect(!text.contains("VM"))
        }
    }

    @Test(arguments: ["ja", "zh-Hans", "zh-Hant"])
    func everyWordIsTranslated(language: String) {
        for notice in [EntitlementNotice.increasedMemoryLimit, .extendedVirtualAddressing, .both] {
            #expect(Say.title(notice, in: language) != Say.title(notice, in: "en"), "\(notice) title in \(language)")
            #expect(
                Say.text(notice, device: "iPhone", in: language) != Say.text(notice, device: "iPhone", in: "en"),
                "\(notice) text in \(language)")
        }
        #expect(Say.label(in: language) != Say.label(in: "en"))
        #expect(Say.hint(in: language) != Say.hint(in: "en"))
    }

    @Test func theButtonOpensTheSideloadingPageOfTheProjectWiki() {
        #expect(EntitlementNotice.guideURL.scheme == "https")
        #expect(EntitlementNotice.guideURL.host == "github.com")
        #expect(EntitlementNotice.guideURL.path.hasSuffix("/wiki/Sideloading"))
    }

    @Test func aHostStatesWhatItsSigningGave() {
        let missing = MemoryEntitlements(increasedMemoryLimit: .missing, extendedVirtualAddressing: .present)
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]),
            freeStorageBytes: 40_000_000_000, idiom: .phone, hasHaptics: true, hasCompass: true, hasCamera: true,
            memoryEntitlements: missing)
        #expect(host.memoryEntitlements == missing)
    }
}

struct EntitlementReportTests {
    @Test func theEntryIsOneEnglishLineNamingEachCapabilityWithItsStatus() {
        let missing = MemoryEntitlements(increasedMemoryLimit: .missing, extendedVirtualAddressing: .present)
        let entry = EntitlementReport.entry(missing)
        #expect(entry.name == "andarium/entitlements.txt")
        #expect(
            String(decoding: entry.data, as: UTF8.self)
                == "Memory capabilities: Increased Memory Limit missing, Extended Virtual Addressing present\n")
        #expect(String(decoding: EntitlementReport.entry(.notApplicable).data, as: UTF8.self).split(separator: "\n").count == 1)
    }

    @Test func theLineIsTheMailsLine() {
        for state in [EntitlementStatus.notApplicable, .present, .missing, .unknown] {
            let entitlements = MemoryEntitlements(increasedMemoryLimit: state, extendedVirtualAddressing: state)
            #expect(EntitlementReport.text(entitlements) == entitlements.reportLine + "\n")
        }
    }
}
