// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// The backing and the text of the notices over Android's screen
/// (`Shared/NoticeBacking.swift`): what the modifier chooses, that the words
/// reach 4.5:1 on the card in both appearances and with Increase Contrast, and
/// that none of the six notices is drawn over glass.
@MainActor
struct NoticeBackingTests {
    @Test func theEdgeIsAHairlineAndOnePointWithIncreaseContrast() {
        #expect(NoticeBacking.edgeWidth(contrast: .standard) == 0.5)
        #expect(NoticeBacking.edgeWidth(contrast: .increased) == 1)
    }

    @Test func theLineUnderATitleIsTheTextColourAtTwoShares() {
        #expect(NoticeBacking.bodyShare(contrast: .standard) == 0.62)
        #expect(NoticeBacking.bodyShare(contrast: .increased) == 0.75)
    }

    // MARK: Contrast

    struct Look: CustomTestStringConvertible, Sendable {
        let style: UIUserInterfaceStyle
        let contrast: UIAccessibilityContrast

        var testDescription: String {
            "\(style == .dark ? "dark" : "light"), \(contrast == .high ? "increased contrast" : "standard contrast")"
        }

        var traits: UITraitCollection {
            UITraitCollection { traits in
                traits.userInterfaceStyle = style
                traits.accessibilityContrast = contrast
                traits.userInterfaceLevel = .base
            }
        }
    }

    static let looks: [Look] = [
        Look(style: .light, contrast: .normal), Look(style: .dark, contrast: .normal),
        Look(style: .light, contrast: .high), Look(style: .dark, contrast: .high),
    ]

    /// WCAG relative luminance of an opaque colour.
    private func luminance(_ components: (r: CGFloat, g: CGFloat, b: CGFloat)) -> Double {
        func linear(_ value: CGFloat) -> Double {
            let c = Double(value)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(components.r) + 0.7152 * linear(components.g) + 0.0722 * linear(components.b)
    }

    private func rgb(_ color: UIColor, _ traits: UITraitCollection) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue)
    }

    private func ratio(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The title is the text colour and the line under it the text colour at
    /// its share, over the card's colour, which is what a notice draws behind
    /// its words whatever Android shows.
    @Test(arguments: looks)
    func theTitleAndTheLineUnderItReachFourPointFiveToOneOnTheCard(_ look: Look) {
        let traits = look.traits
        let card = rgb(.secondarySystemGroupedBackground, traits)
        let text = rgb(.label, traits)
        let share = NoticeBacking.bodyShare(contrast: look.contrast == .high ? .increased : .standard)
        let line = (
            r: share * text.r + (1 - share) * card.r, g: share * text.g + (1 - share) * card.g,
            b: share * text.b + (1 - share) * card.b)
        #expect(ratio(luminance(text), luminance(card)) >= 4.5, "the title, \(look.testDescription)")
        #expect(ratio(luminance(line), luminance(card)) >= 4.5, "the line under it, \(look.testDescription)")
    }

    private func blend(_ top: UIColor, alpha: CGFloat, over bottom: UIColor, _ traits: UITraitCollection) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let t = rgb(top, traits), b = rgb(bottom, traits)
        return (alpha * t.r + (1 - alpha) * b.r, alpha * t.g + (1 - alpha) * b.g, alpha * t.b + (1 - alpha) * b.b)
    }

    /// The words of a bordered button are 4.5:1 on their own fill. The
    /// system's fill is the accent at a share of its own over the card; the
    /// test takes 30%, which is more than it draws, so the floor holds with room.
    @Test(arguments: [Look(style: .light, contrast: .normal), Look(style: .dark, contrast: .normal)])
    func theWordsOnABorderedButtonReachFourPointFiveToOneOnTheirFill(_ look: Look) throws {
        let traits = look.traits
        let accent = try #require(UIColor(named: "AccentColor"))
        let fill = blend(accent, alpha: 0.3, over: .secondarySystemGroupedBackground, traits)
        let words = rgb(NoticeBacking.buttonWords, traits)
        #expect(ratio(luminance(words), luminance(fill)) >= 4.5, "the words, \(look.testDescription)")
        // And on the card itself, where the fill ends.
        #expect(ratio(luminance(words), luminance(rgb(.secondarySystemGroupedBackground, traits))) >= 4.5)
    }

    /// White words on a prominent button's fill: dark mode uses the notice's
    /// fill, which is 4.5:1 or more (the dark accent is 3.7:1); light mode keeps
    /// the system's, which is the accent.
    @Test func theWhiteWordsOnAProminentButtonReachFourPointFiveToOneInDarkMode() throws {
        let dark = Look(style: .dark, contrast: .normal).traits
        let fill = rgb(NoticeBacking.prominentFill, dark)
        #expect(ratio(luminance((1, 1, 1)), luminance(fill)) >= 4.5)
        let accentInDark = rgb(try #require(UIColor(named: "AccentColor")), dark)
        #expect(ratio(luminance((1, 1, 1)), luminance(accentInDark)) < 4.5, "the system's fill is what needed the change")
        let light = Look(style: .light, contrast: .normal).traits
        #expect(ratio(luminance((1, 1, 1)), luminance(rgb(try #require(UIColor(named: "AccentColor")), light))) >= 4.5)
    }

    // MARK: No glass

    /// The classes of the layers glass draws: the layer that copies and blurs
    /// what is behind it, and the shape layers of its rim.
    private func glassLayers(in layer: CALayer, depth: Int = 0) -> Int {
        guard depth < 64 else { return 0 }
        let name = String(describing: type(of: layer))
        var count = name.contains("Backdrop") || name.contains("SDF") ? 1 : 0
        for sublayer in layer.sublayers ?? [] { count += glassLayers(in: sublayer, depth: depth + 1) }
        return count
    }

    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000)

    private var model: AppModel {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1")
        return AppModel(
            guest: Guest.fresh(on: host), host: host, system: system, capabilities: .device, createRequirementBytes: 1)
    }

    private var component: AndroidComponent {
        AndroidComponent(packageName: "com.example.comethop", activityClass: "com.example.comethop.MainActivity")!
    }

    /// A request to open an app, made as the model makes one.
    private var request: AppOpenRequest? {
        var state = AppOpenState()
        _ = state.request(
            component, label: "Comet Hop",
            in: AppOpenSituation(
                phase: .running(.normal), plan: .normal, verdict: .allowed(.normal),
                holdsGuestFiles: false, spacePaused: false),
            now: Date())
        return state.pending?.request
    }

    /// The glass layers of `view` drawn in the host window over a plain
    /// screen, once SwiftUI has committed it.
    private func glassLayers(of view: some View) async throws -> Int {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let controller = UIHostingController(
            rootView: view.environment(model).dynamicTypeSize(.large).frame(width: 390).background(Color.white))
        lease.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        controller.view.layoutIfNeeded()
        return glassLayers(in: controller.view.layer)
    }

    @Test func theCheckSeesGlassWhereThereIsGlass() async throws {
        let glass = try await glassLayers(
            of: Text(verbatim: "Glass").padding(20).glassEffect(.regular, in: .rect(cornerRadius: 22)))
        #expect(glass > 0, "a notice drawn on glass would show a backdrop or shape layer of its glass")
    }

    @Test func aViewWithTheBackingHasNoGlassUnderIt() async throws {
        #expect(try await glassLayers(of: Text(verbatim: "Card").padding(20).noticeBacking()) == 0)
        #expect(try await glassLayers(of: Text(verbatim: "Pill").padding(20).noticeBacking(.capsule)) == 0)
    }

    private func spaceCard(_ pause: SpacePause) -> LowSpaceOverlay {
        LowSpaceOverlay(pause: pause, resume: {}, shutDown: {}, checkAgain: {})
    }

    /// The notices and the card that says Android is paused for want of
    /// space, which is also read over Android's screen.
    @Test func noneOfTheNoticesNorTheSpaceCardIsDrawnOnGlass() async throws {
        let request = try #require(request)
        let banner = AppOpenBanner(
            serial: 1, failure: .tookTooLong, label: "Comet Hop", app: component, component: component, shownAt: Date())
        let notices: [(name: String, view: AnyView)] = [
            ("network", AnyView(NetworkNoticeBanner(denial: .wifi, openSettings: {}, dismiss: {}))),
            ("graphics memory", AnyView(GraphicsNoticeBanner(dismiss: {}))),
            ("heat", AnyView(ThermalNoticeBanner(ask: {}, dismiss: {}))),
            ("camera", AnyView(CameraNoticeBanner(notice: .cameraOff, dismiss: {}))),
            ("camera paused", AnyView(CameraNoticeBanner(notice: .pausedForOtherApps, dismiss: {}))),
            ("location off", AnyView(LocationNoticeBanner(cause: .off, fix: {}, notNow: {}))),
            ("location not allowed", AnyView(LocationNoticeBanner(cause: .notAllowed, fix: {}, notNow: {}))),
            ("location services off", AnyView(LocationNoticeBanner(cause: .servicesOff, fix: {}, notNow: {}))),
            ("location is on", AnyView(LocationOnBanner())),
            ("app opening", AnyView(AppOpenPill(request: request))),
            ("app failing to open", AnyView(AppOpenFailureBanner(banner: banner, retry: {}, dismiss: {}))),
            ("space paused", AnyView(spaceCard(SpacePause(freeBytes: 820 * Limits.bytesPerMiB)))),
            ("space, Android still running", AnyView(spaceCard(SpacePause(freeBytes: 820 * Limits.bytesPerMiB, stage: .notPaused)))),
        ]
        for notice in notices {
            #expect(try await glassLayers(of: notice.view) == 0, "the \(notice.name) notice")
        }
    }
}
