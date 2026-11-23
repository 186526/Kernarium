// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// Home's "Whole screen" on a folding iPhone: the row is there only where the display folds, beside
/// Resolution, and VoiceOver reaches it as one element, its switch, which carries the title
/// (`FoldSessionHostingTests` has the layout in every pose and Home's resolution following the switch).
@MainActor
@Suite(.serialized)
struct WholeScreenSwitchTests {
    private static let title = "Whole screen"

    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    /// Home with a machine to start, on a display that reads as `fold` (nil: one that does not fold).
    private func model(fold: FoldReading?) -> AppModel {
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1
        )
        model.launchApplied = true
        model.driver = StubDriver(plan: .normal)
        model.phase = .home
        model.fold = fold
        return model
    }

    /// An accessibility element as Home draws it.
    private struct Element {
        var label: String
        var value: String?
        var frame: CGRect
        var traits: UIAccessibilityTraits
        var node: NSObject
    }

    private static func elements(in root: UIView) -> [Element] {
        var found: [Element] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ node: NSObject, depth: Int) {
            guard depth < 64, seen.insert(ObjectIdentifier(node)).inserted else { return }
            if let label = node.accessibilityLabel, !label.isEmpty {
                found.append(Element(
                    label: label, value: node.accessibilityValue, frame: node.accessibilityFrame,
                    traits: node.accessibilityTraits, node: node))
            }
            var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            if let view = node as? UIView { children += view.subviews }
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return found
    }

    /// Home hosted in a view tall enough to draw every section, which a test reads the accessibility tree of and
    /// acts on. The model's fold reading stays as the test gave it: nothing here reads the scene's.
    private final class HomeHost {
        let lease: HostWindow.Lease
        let container = UIViewController()
        let controller: UIHostingController<AnyView>

        init(_ model: AppModel) async throws {
            lease = try await HostWindow.take()
            lease.window.rootViewController = container
            controller = UIHostingController(
                rootView: AnyView(HomeView(hints: ScreenHints()).environment(model)))
            container.addChild(controller)
            controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 2600)
            container.view.addSubview(controller.view)
            controller.didMove(toParent: container)
        }

        func end() {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            lease.give()
        }

        /// The elements in the order VoiceOver reads them, once Home has drawn the same ones four times
        /// running.
        func settled() async throws -> [Element] {
            var found: [Element] = []
            var steady = 0
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline, steady < 4 {
                try await Task.sleep(for: .milliseconds(250))
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                let elements = WholeScreenSwitchTests.elements(in: controller.view)
                steady = !elements.isEmpty && elements.map(\.label) == found.map(\.label) ? steady + 1 : 0
                found = elements
            }
            return found
        }
    }

    private static let poses: [(String, FoldReading?)] = [
        ("an iPhone, an iPad or a Mac (no hinge)", nil),
        ("cover", FoldSessionHostingTests.Pose.cover.reading),
        ("cover, turned", FoldSessionHostingTests.Pose.coverTurned.reading),
        ("upright, book", FoldSessionHostingTests.Pose.uprightBook.reading),
        ("upright, flat", FoldSessionHostingTests.Pose.uprightFlat.reading),
        ("turned, book (standing)", FoldSessionHostingTests.Pose.turnedBook.reading),
        ("turned, flat", FoldSessionHostingTests.Pose.turnedFlat.reading),
    ]

    /// Home's own row, in the Virtual machine group beside Resolution, shown where the display folds, in any of
    /// its poses, and nowhere else.
    @Test(arguments: poses.indices)
    func theRowShowsOnlyOnADisplayThatFolds(_ index: Int) async throws {
        let (name, fold) = Self.poses[index]
        let home = try await HomeHost(model(fold: fold))
        defer { home.end() }
        let labels = try await home.settled().map(\.label)
        #expect(labels.contains(Self.title) == (fold != nil), "\(name): \(labels)")
        // Home itself is there either way.
        #expect(labels.contains { $0.hasPrefix("Resolution") }, "\(name): \(labels)")
    }

    /// The row is Resolution's neighbour: after it and before Storage, in the group of the machine's system. It
    /// needs a machine, as Resolution does, so Home before one exists has none.
    @Test(arguments: [FoldSessionHostingTests.Pose.cover, .uprightFlat])
    func theRowFollowsResolutionAndNeedsAMachine(_ pose: FoldSessionHostingTests.Pose) async throws {
        let home = try await HomeHost(model(fold: pose.reading))
        let labels = try await home.settled().map(\.label)
        home.end()
        let at = { (prefix: String) in labels.firstIndex { $0.hasPrefix(prefix) } ?? Int.max }
        #expect(at("Resolution") < at(Self.title), "\(pose): the order is \(labels)")
        #expect(at(Self.title) < at("Storage"), "\(pose): the order is \(labels)")
        let without = model(fold: pose.reading)
        without.guest = nil
        let welcome = try await HomeHost(without)
        defer { welcome.end() }
        let before = try await welcome.settled().map(\.label)
        #expect(!before.contains(Self.title), "\(pose): \(before)")
    }

    /// VoiceOver reaches the row as one element: its switch, which states its value and toggles, and carries the
    /// title. The words beside it are for the eye, and no second stop is called by the title; the note and its
    /// button of Settings' row are gone.
    @Test(arguments: [FoldSessionHostingTests.Pose.cover, .uprightFlat])
    func voiceOverReachesTheRowAsItsSwitchAlone(_ pose: FoldSessionHostingTests.Pose) async throws {
        let model = model(fold: pose.reading)
        let home = try await HomeHost(model)
        defer { home.end() }
        let elements = try await home.settled()
        let labels = elements.map(\.label)
        let toggle = try #require(elements.first { $0.label == Self.title }, "no switch in \(labels)")
        #expect(toggle.traits.contains(.toggleButton), "the switch is \(toggle.traits)")
        #expect(toggle.value == (model.wholeScreen ? "1" : "0"), "the switch says \(String(describing: toggle.value))")
        #expect(labels.filter { $0 == Self.title }.count == 1, "\(labels)")
        #expect(!labels.contains { $0.contains("About") || $0.contains("Available for iPhone Duo") }, "\(labels)")
        // The switch toggles, in both directions, and the model keeps what it was set to.
        let before = model.wholeScreen
        #expect(toggle.node.accessibilityActivate())
        #expect(model.wholeScreen == !before)
        #expect(toggle.node.accessibilityActivate())
        #expect(model.wholeScreen == before)
    }
}
