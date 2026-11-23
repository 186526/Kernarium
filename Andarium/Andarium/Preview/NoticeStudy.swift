// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The Simulator preview's stand-ins for judging the session notices
/// (`Shared/NoticeBacking.swift`): Android screens of one flat colour or a
/// busy picture to put them over, the six notices in one column, and a column
/// of notices that shows the choices for the words on a bordered button.
/// A measuring run reads the words' frames from `notice-report.json`.
///
/// `-screen session-notices` draws the six notices, `-screen
/// session-notice-buttons` the buttons' choices (`-noticeButtons`), over the
/// screen `-androidScreen white|black|photo` names (`light` and `dark` keep
/// their meaning for the side keys and the text message bar).
enum NoticeStudy {
    case notices
    case buttons

    static var current: NoticeStudy? {
        switch UserDefaults.standard.string(forKey: "screen") {
        case "session-notices": .notices
        case "session-notice-buttons": .buttons
        default: nil
        }
    }
}

/// The Android screen behind the notices, from `-androidScreen`.
enum NoticeMockScreen {
    case white
    case black
    /// A busy, photo-like picture made of random shapes: bright sky, a dark
    /// skyline with lit windows across the top, bokeh and grain.
    case photo

    static var stored: NoticeMockScreen? {
        switch UserDefaults.standard.string(forKey: "androidScreen") {
        case "white": .white
        case "black": .black
        case "photo": .photo
        default: nil
        }
    }

    @ViewBuilder
    var view: some View {
        switch self {
        case .white: plain(.white, darkIcons: true)
        case .black: plain(.black, darkIcons: false)
        case .photo:
            GeometryReader { geo in
                ZStack(alignment: .top) {
                    Image("NoticePhoto")
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                    AndroidStatusBar(time: "9:41")
                }
            }
        }
    }

    private func plain(_ color: Color, darkIcons: Bool) -> some View {
        ZStack(alignment: .top) {
            color
            AndroidStatusBar(time: "9:41", dark: darkIcons)
        }
    }
}

/// The six notices of the session in one column, as `SessionNoticesOverlay`
/// draws them (the same views, in its order), with the words of the Wi-Fi
/// denial, the camera that is off and an app that took too long to open.
struct NoticeStudyColumn: View {
    private static let app = AddToHomePreview.app

    /// A request to open the app, made as the model makes one, for the pill.
    private static var request: AppOpenRequest? {
        var state = AppOpenState()
        _ = state.request(
            app.component, label: app.label,
            in: AppOpenSituation(
                phase: .running(.normal), plan: .normal, verdict: .allowed(.normal),
                holdsGuestFiles: false, spacePaused: false),
            now: Date())
        return state.pending?.request
    }

    var body: some View {
        VStack(spacing: StatsPlacement.noticeGap) {
            if let request = Self.request { AppOpenPill(request: request) }
            AppOpenFailureBanner(
                banner: AppOpenBanner(
                    serial: 1, failure: .tookTooLong, label: Self.app.label, app: Self.app.component,
                    component: Self.app.component, shownAt: Date()),
                retry: {}, dismiss: {})
            NetworkNoticeBanner(denial: .wifi, openSettings: {}, dismiss: {})
            GraphicsNoticeBanner(dismiss: {})
            ThermalNoticeBanner(ask: {}, dismiss: {})
            CameraNoticeBanner(notice: .cameraOff, dismiss: {})
        }
        .padding(.top, StatsPlacement.noticeTopAlone)
        .task { await NoticeReport.write(after: .seconds(1.5)) }
    }
}

// MARK: The words on a bordered button

/// The choices for the words on a notice's bordered buttons (Dismiss, Try
/// Again, Not now), from `-noticeButtons`: today's is the control. The
/// notices' own buttons stay today's until one is chosen.
enum NoticeButtonOption: String, CaseIterable {
    /// The system's bordered button: the accent colour on its tinted fill.
    case today
    /// The words in a deeper accent, on the same fill.
    case darker
    /// A stronger fill, with the words in the text colour.
    case fill
    /// The words in the text colour, on the same fill.
    case text

    static var stored: NoticeButtonOption {
        UserDefaults.standard.string(forKey: "noticeButtons").flatMap(Self.init(rawValue:)) ?? .today
    }
}

private extension Color {
    /// The accent, deepened in light mode and lightened in dark mode.
    static var accentWords: Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.50, green: 0.86, blue: 0.83, alpha: 1)
            : UIColor(red: 0.04, green: 0.33, blue: 0.31, alpha: 1) })
    }
}

/// A bordered button in one of the choices; the prominent one is as the
/// notices draw it and is not one of the choices.
private struct StudyButton: View {
    let words: String
    let option: NoticeButtonOption
    var prominent = false

    var body: some View {
        if prominent {
            Button {} label: { Text(verbatim: words) }
                .buttonStyle(.borderedProminent)
        } else {
            switch option {
            case .today:
                Button {} label: { Text(verbatim: words) }
                    .buttonStyle(.bordered)
            case .darker:
                Button {} label: { Text(verbatim: words).foregroundStyle(Color.accentWords) }
                    .buttonStyle(.bordered)
            case .fill:
                Button {} label: { Text(verbatim: words).foregroundStyle(Color(.label)) }
                    .buttonStyle(.bordered)
                    .background(Color.accentColor.opacity(0.30), in: .capsule)
            case .text:
                Button {} label: { Text(verbatim: words).foregroundStyle(Color(.label)) }
                    .buttonStyle(.bordered)
            }
        }
    }
}

/// A notice as the network notice and the location notice that follows it
/// draw one: a symbol, a title, a line, and a row of buttons.
private struct StudyNotice: View {
    let symbol: String
    let title: String
    let text: String
    let primary: String
    let secondary: String
    let option: NoticeButtonOption

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(Color.orange)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).noticeTitleText()
                    Text(verbatim: text)
                        .noticeBodyText()
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    StudyButton(words: primary, option: option, prominent: true)
                    StudyButton(words: secondary, option: option)
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .frame(maxWidth: 480, alignment: .leading)
        .noticeBacking()
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }
}

/// The buttons' choices in two notices that carry them: the network notice's
/// words with Open Settings and Dismiss, and a location notice's with Turn On
/// and Not now. Its words are the study's own and are not a notice's wording.
struct NoticeButtonColumn: View {
    var body: some View {
        let option = NoticeButtonOption.stored
        VStack(spacing: StatsPlacement.noticeGap) {
            StudyNotice(
                symbol: "wifi.slash", title: "Wi-Fi is blocked",
                text: "Android can\u{2019}t reach the internet over Wi-Fi. Allow wireless data for Andarium in Settings.",
                primary: "Open Settings", secondary: "Dismiss", option: option)
            StudyNotice(
                symbol: "location.slash.fill", title: "Location is off",
                text: "Android asked for this device\u{2019}s location.",
                primary: "Turn On", secondary: "Not now", option: option)
        }
        .padding(.top, StatsPlacement.noticeTopAlone)
        .task { await NoticeReport.write(after: .seconds(1.5)) }
    }
}

// MARK: The measuring report

/// What a measuring run needs of the screen: each accessibility element's
/// label, kind and frame in points, and the settings that decide the look,
/// written to `notice-report.json` in the caches directory. A run measures
/// the pixels of a screenshot inside those frames.
@MainActor
enum NoticeReport {
    static func write(after delay: Duration) async {
        try? await Task.sleep(for: delay)
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        var elements: [[String: Any]] = []
        func visit(_ node: NSObject, depth: Int) {
            guard depth < 64 else { return }
            if let label = node.accessibilityLabel, !label.isEmpty {
                let frame = node.accessibilityFrame
                elements.append([
                    "label": label, "id": (node as? UIAccessibilityIdentification)?.accessibilityIdentifier ?? "",
                    "button": node.accessibilityTraits.contains(.button),
                    "x": frame.minX, "y": frame.minY, "w": frame.width, "h": frame.height,
                ])
            }
            var children = (node.accessibilityElements ?? []).compactMap { $0 as? NSObject }
            if let view = node as? UIView { children += view.subviews }
            for child in children { visit(child, depth: depth + 1) }
        }
        window.layoutIfNeeded()
        visit(window, depth: 0)
        let record: [String: Any] = [
            "scale": window.traitCollection.displayScale,
            "style": window.traitCollection.userInterfaceStyle == .dark ? "dark" : "light",
            "reduceTransparency": UIAccessibility.isReduceTransparencyEnabled,
            "increaseContrast": UIAccessibility.isDarkerSystemColorsEnabled,
            "buttons": NoticeButtonOption.stored.rawValue,
            "elements": elements,
        ]
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        try? data.write(to: caches.appendingPathComponent("notice-report.json"), options: .atomic)
    }
}
