// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// The card for a capability this installation was signed without, on Home and
/// Welcome: it shows for each state of what is missing, its button reaches the
/// project's page, it has no close button, Start stays possible, a session
/// shows none, and the Simulator, which has nothing to lack, shows nothing.
/// SwiftUI publishes its accessibility elements only while application
/// accessibility is on (the Simulator preference
/// `ApplicationAccessibilityEnabled`); a run without it finds none and fails.
@MainActor
@Suite(.serialized)
struct EntitlementNoticeScreenTests {
    private static let missingMemory = MemoryEntitlements(
        increasedMemoryLimit: .missing, extendedVirtualAddressing: .present)
    private static let missingSpace = MemoryEntitlements(
        increasedMemoryLimit: .present, extendedVirtualAddressing: .missing)
    private static let missingBoth = MemoryEntitlements(
        increasedMemoryLimit: .missing, extendedVirtualAddressing: .missing)

    private func model(_ entitlements: MemoryEntitlements, guest: Bool = true) -> AppModel {
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]),
            freeStorageBytes: 40_000_000_000, memoryEntitlements: entitlements)
        let model = AppModel(
            guest: guest ? Guest.fresh(on: host) : nil, host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages",
                appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        model.launchApplied = true
        model.driver = StubDriver(plan: .normal)
        model.phase = .home
        return model
    }

    private func button(labelled label: String, in node: NSObject, depth: Int = 0) -> NSObject? {
        if node.accessibilityLabel == label, node.accessibilityTraits.contains(.button) { return node }
        guard depth < 64 else { return nil }
        var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = node as? UIView { children += view.subviews }
        for child in children {
            if let found = button(labelled: label, in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    private func element(containing text: String, in node: NSObject, depth: Int = 0) -> NSObject? {
        if let label = node.accessibilityLabel, label.contains(text) { return node }
        guard depth < 64 else { return nil }
        var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = node as? UIView { children += view.subviews }
        for child in children {
            if let found = element(containing: text, in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    /// Every accessibility label under `node`, for a message that says what a screen did show.
    private func labels(in node: NSObject, depth: Int = 0) -> [String] {
        var found = node.accessibilityLabel.map { [$0] } ?? []
        guard depth < 64 else { return found }
        var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = node as? UIView { children += view.subviews }
        for child in children { found += labels(in: child, depth: depth + 1) }
        return found
    }

    /// Waits up to ten seconds for what `look` finds.
    private func eventually<Found>(_ look: () -> Found?) async -> Found? {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let found = look() { return found }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return look()
    }

    private func home(_ model: AppModel, in lease: HostWindow.Lease) -> UIViewController {
        let controller = AndariumHostingController(
            rootView: RootView(entry: AppEntry(overrides: LaunchOverrides())).environment(model), model: model)
        lease.window.rootViewController = controller
        return controller
    }

    // MARK: The model

    @Test func theModelShowsTheNoticeOfWhatIsMissingAndNothingElse() {
        #expect(model(Self.missingMemory).entitlementNoticeShowing == .increasedMemoryLimit)
        #expect(model(Self.missingSpace).entitlementNoticeShowing == .extendedVirtualAddressing)
        #expect(model(Self.missingBoth).entitlementNoticeShowing == .both)
        #expect(model(.notApplicable).entitlementNoticeShowing == nil)
        let unknown = MemoryEntitlements(increasedMemoryLimit: .unknown, extendedVirtualAddressing: .unknown)
        #expect(model(unknown).entitlementNoticeShowing == nil)
        let present = MemoryEntitlements(increasedMemoryLimit: .present, extendedVirtualAddressing: .present)
        #expect(model(present).entitlementNoticeShowing == nil)
    }

    @Test func theSimulatorHasNothingToLack() {
        #expect(AppEntry.memoryEntitlements() == .notApplicable)
    }

    @Test func howToFixOpensTheGuideThroughTheModel() {
        let model = model(Self.missingBoth)
        var opened: [URL] = []
        model.openAddress = { opened.append($0) }
        model.openSideloadingGuide()
        #expect(opened == [EntitlementNotice.guideURL(in: InfoSheet.projectURL)])
        #expect(opened.first?.absoluteString == InfoSheet.projectURL.absoluteString + "/wiki/Sideloading")
    }

    // MARK: The screens

    @Test(arguments: [
        (EntitlementNotice.increasedMemoryLimit, "Installed without Increased Memory Limit"),
        (EntitlementNotice.extendedVirtualAddressing, "Installed without Extended Virtual Addressing"),
        (EntitlementNotice.both, "Installed without two memory capabilities"),
    ])
    func homeShowsTheCardForEachStateWithStartAndTheButton(notice: EntitlementNotice, title: String) async throws {
        let entitlements: MemoryEntitlements =
            switch notice {
            case .increasedMemoryLimit: Self.missingMemory
            case .extendedVirtualAddressing: Self.missingSpace
            case .both: Self.missingBoth
            }
        let model = model(entitlements)
        var opened: [URL] = []
        model.openAddress = { opened.append($0) }
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = home(model, in: lease)
        let fix = await eventually { element(containing: "How to fix", in: controller.view) }
        if fix == nil { Issue.record("Home showed: \(labels(in: controller.view))") }
        let found = try #require(fix, "Home shows How to fix: is application accessibility on in this Simulator?")
        #expect(element(containing: title, in: controller.view) != nil, "the card's title reads \(title)")
        #expect(button(labelled: "Dismiss", in: controller.view) == nil, "the card has no close button")
        #expect(found.accessibilityActivate())
        #expect(opened == [EntitlementNotice.guideURL(in: InfoSheet.projectURL)], "How to fix reaches the model and the page")
        let start = try #require(button(labelled: "Start", in: controller.view), "Start is on Home")
        #expect(!start.accessibilityTraits.contains(.notEnabled), "Start stays possible")
    }

    @Test func homeShowsNoCardWhereNothingIsMissing() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = home(model(.notApplicable), in: lease)
        let start = await eventually { button(labelled: "Start", in: controller.view) }
        try #require(start != nil, "Home is up: is application accessibility on in this Simulator?")
        try await Task.sleep(for: .milliseconds(500))
        #expect(element(containing: "How to fix", in: controller.view) == nil)
        #expect(element(containing: "Installed without", in: controller.view) == nil)
    }

    @Test func welcomeShowsTheCardBesideSetUpWhichStaysPossible() async throws {
        let model = model(Self.missingBoth, guest: false)
        var opened: [URL] = []
        model.openAddress = { opened.append($0) }
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = home(model, in: lease)
        let fix = await eventually { element(containing: "How to fix", in: controller.view) }
        if fix == nil { Issue.record("Welcome showed: \(labels(in: controller.view))") }
        let found = try #require(fix, "Welcome shows How to fix: is application accessibility on in this Simulator?")
        #expect(element(containing: "Installed without two memory capabilities", in: controller.view) != nil)
        #expect(button(labelled: "Dismiss", in: controller.view) == nil, "the card has no close button")
        #expect(found.accessibilityActivate())
        #expect(opened == [EntitlementNotice.guideURL(in: InfoSheet.projectURL)])
        let setUp = try #require(button(labelled: "Set up virtual machine", in: controller.view))
        #expect(!setUp.accessibilityTraits.contains(.notEnabled), "setting up stays possible")
    }

    @Test func welcomeShowsNoCardWhereNothingIsMissing() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = home(model(.notApplicable, guest: false), in: lease)
        let setUp = await eventually { button(labelled: "Set up virtual machine", in: controller.view) }
        try #require(setUp != nil, "Welcome is up: is application accessibility on in this Simulator?")
        try await Task.sleep(for: .milliseconds(500))
        #expect(element(containing: "How to fix", in: controller.view) == nil)
    }

    /// A place shorter than the card (Welcome on the cover of a folding phone)
    /// squeezes what has no fixed height; the title is not cut short to one line.
    @Test func aShortPlaceDoesNotCutTheTitleShort() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        func height(of place: CGFloat) async throws -> CGFloat {
            let card = NoticeCard(
                symbol: "memorychip", color: .orange, title: EntitlementNotice.both.title,
                text: EntitlementNotice.both.text(deviceName: "iPhone")
            )
            .frame(width: 330, height: place, alignment: .top)
            let controller = UIHostingController(rootView: card)
            lease.window.rootViewController = controller
            controller.view.layoutIfNeeded()
            let found = await eventually { element(containing: "Installed without two memory", in: controller.view) }
            return try #require(found, "the card is up: is application accessibility on in this Simulator?").accessibilityFrame.height
        }
        let roomy = try await height(of: 600)
        let short = try await height(of: 60)
        #expect(short >= roomy - 1, "the card is \(short) points in a short place and \(roomy) in a tall one")
    }

    @Test func aSessionShowsNoCard() async throws {
        let model = model(Self.missingBoth)
        model.phase = .running(.normal)
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = UIHostingController(rootView: SessionNoticesOverlay().environment(model))
        lease.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        #expect(element(containing: "How to fix", in: controller.view) == nil)
        #expect(element(containing: "Installed without", in: controller.view) == nil)
    }
}
