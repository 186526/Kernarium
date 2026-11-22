// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// Settings' "Use the whole inner screen" on a folding iPhone: the row is there only where the display folds,
/// VoiceOver reaches its switch and its note as two labelled elements, and the guest follows the switch
/// (`FoldSessionHostingTests` has the layout in every pose).
@MainActor
@Suite(.serialized)
struct WholeInnerScreenSwitchTests {
    private static let title = "Use the whole inner screen"
    private static let noteLabel = "About Use the whole inner screen"

    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private func model(fold: FoldReading?, mode: StartMode = .normal) -> AppModel {
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1
        )
        model.driver = StubDriver(plan: .normal)
        model.refreshPlan()
        model.start(mode)
        model.finishBoot(mode == .recovery ? .recovery : .normal)
        model.fold = fold
        return model
    }

    /// An accessibility element as Settings draws it.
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

    /// Settings hosted in a view tall enough to draw every section, which a test reads the accessibility tree of
    /// and acts on.
    private final class Settings {
        let lease: HostWindow.Lease
        let container = UIViewController()
        let controller: UIHostingController<AnyView>

        init(_ model: AppModel) async throws {
            lease = try await HostWindow.take()
            lease.window.rootViewController = container
            controller = UIHostingController(rootView: AnyView(SessionSettingsSheet(large: true).environment(model)))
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

        /// The elements in the order VoiceOver reads them, once Settings has drawn the same ones four times
        /// running.
        func settled() async throws -> [Element] {
            var found: [Element] = []
            var steady = 0
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline, steady < 4 {
                try await Task.sleep(for: .milliseconds(250))
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                let elements = WholeInnerScreenSwitchTests.elements(in: controller.view)
                steady = !elements.isEmpty && elements.map(\.label) == found.map(\.label) ? steady + 1 : 0
                found = elements
            }
            return found
        }
    }

    private static let poses: [(String, FoldReading?)] = [
        ("an iPhone, an iPad or a Mac (no hinge)", nil),
        ("cover", FoldSessionHostingTests.Pose.cover.reading),
        ("upright, book", FoldSessionHostingTests.Pose.uprightBook.reading),
        ("upright, flat", FoldSessionHostingTests.Pose.uprightFlat.reading),
        ("turned, book (standing)", FoldSessionHostingTests.Pose.turnedBook.reading),
        ("turned, flat", FoldSessionHostingTests.Pose.turnedFlat.reading),
    ]

    /// The row is Settings' own section and shows where the display folds, in any of its poses, and nowhere
    /// else: the switch and the button of its note both.
    @Test(arguments: poses.indices)
    func theRowShowsOnlyOnADisplayThatFolds(_ index: Int) async throws {
        let (name, fold) = Self.poses[index]
        let settings = try await Settings(model(fold: fold))
        defer { settings.end() }
        let labels = try await settings.settled().map(\.label)
        #expect(labels.contains(Self.title) == (fold != nil), "\(name): \(labels)")
        #expect(labels.contains(Self.noteLabel) == (fold != nil), "\(name): \(labels)")
        // Settings itself is there either way.
        #expect(labels.contains { $0.contains("pointer") || $0.contains("CPU") || $0.contains("When hot") }, "\(name): \(labels)")
    }

    /// Recovery's Settings has the row too: it shows where the display folds, in a normal run and in Recovery.
    @Test func theRowShowsInRecoveryToo() async throws {
        let settings = try await Settings(model(fold: FoldSessionHostingTests.Pose.uprightFlat.reading, mode: .recovery))
        defer { settings.end() }
        let labels = try await settings.settled().map(\.label)
        #expect(labels.contains(Self.title) && labels.contains(Self.noteLabel), "\(labels)")
    }

    /// VoiceOver reaches the switch and the note as two elements, each with its own label: a switch that
    /// states its value and toggles, and a button that opens the note, with the switch read first.
    @Test func voiceOverReachesTheSwitchAndItsNoteAsTwoLabelledElements() async throws {
        let model = model(fold: FoldSessionHostingTests.Pose.uprightFlat.reading)
        let settings = try await Settings(model)
        defer { settings.end() }
        let elements = try await settings.settled()
        let labels = elements.map(\.label)
        let toggle = try #require(elements.first { $0.label == Self.title }, "no switch in \(labels)")
        let note = try #require(elements.first { $0.label == Self.noteLabel }, "no note button in \(labels)")
        #expect(toggle.node !== note.node)
        #expect(toggle.traits.contains(.toggleButton), "the switch is \(toggle.traits)")
        #expect(toggle.value == (model.wholeInnerDisplay ? "1" : "0"), "the switch says \(String(describing: toggle.value))")
        #expect(note.traits.contains(.button), "the note is \(note.traits)")
        #expect(!toggle.frame.intersects(note.frame), "the switch at \(toggle.frame) and the note at \(note.frame) overlap")
        // The words beside them are for the eye: nothing else is called by the title.
        #expect(labels.filter { $0 == Self.title }.count == 1, "\(labels)")
        // The switch is read first, then its note.
        let at = { (label: String) in labels.firstIndex(of: label) ?? Int.max }
        #expect(at(Self.title) < at(Self.noteLabel), "the order is \(labels)")
        // The switch toggles, and the note opens.
        let before = model.wholeInnerDisplay
        #expect(toggle.node.accessibilityActivate())
        #expect(model.wholeInnerDisplay == !before)
        #expect(note.node.accessibilityActivate())
    }
}
