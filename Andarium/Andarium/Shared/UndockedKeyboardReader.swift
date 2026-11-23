// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What `UndockedKeyboardReader` reports: the size of the space it fills and,
/// while the keyboard is on screen and not docked, the keyboard's frame in
/// that space.
struct UndockedKeyboard: Equatable {
    var container: CGSize = .zero
    var frame: CGRect?
}

/// A view that fills the space of the view it backs and reports where the
/// iPad's undocked keyboard (floating, split or detached from the bottom)
/// is in it (`TextBarKeyboard`). A docked keyboard, and any keyboard on an
/// iPhone, reports none: the system's safe area already keeps content off it.
/// The keyboard's own frame comes from its notifications, because the safe
/// area and the keyboard layout guide report an undocked keyboard as a band
/// at the bottom of the screen and not where the keyboard is.
struct UndockedKeyboardReader: UIViewRepresentable {
    let report: (UndockedKeyboard) -> Void

    func makeUIView(context: Context) -> UndockedKeyboardView {
        let view = UndockedKeyboardView()
        view.report = report
        return view
    }

    func updateUIView(_ view: UndockedKeyboardView, context: Context) {
        view.report = report
    }
}

final class UndockedKeyboardView: UIView {
    var report: ((UndockedKeyboard) -> Void)?
    /// The undocked keyboard in the screen's space, as its last notification said.
    private var screenFrame: CGRect?
    private var reported = UndockedKeyboard()
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        screenFrame = nil
        guard window != nil else { return }
        // Only the frame says what a notification means, not its name: a keyboard that floats reports
        // will-hide with its own frame.
        let names: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidChangeFrameNotification, UIResponder.keyboardWillHideNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated { self?.keyboardMoved(to: end) }
            }
        }
        publishSoon()
    }

    private func keyboardMoved(to end: CGRect?) {
        guard let window, let end else { return }
        if end.width > 0, end.height > 0 {
            // A keyboard on screen: docked, which the safe area keeps content off, or not.
            screenFrame = TextBarKeyboard.undockedFrame(end, screen: window.screen.coordinateSpace.bounds)
        } else if !window.hasTextInputInFocus {
            // The keyboard going. While a text input has it, an empty frame is only the docked keyboard making
            // way for a floating one, which the system does not always follow with the floating one's frame.
            screenFrame = nil
        }
        publish()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The space this view fills changes with the bar and the safe area, which moves the keyboard in it.
        publishSoon()
    }

    /// A layout runs inside SwiftUI's own, which must not be asked for another from within.
    private func publishSoon() {
        Task { @MainActor [weak self] in self?.publish() }
    }

    private func publish() {
        guard let space = window?.screen.coordinateSpace else { return }
        let local = screenFrame.map { convert($0, from: space) }
        let now = UndockedKeyboard(container: bounds.size, frame: local)
        guard now != reported else { return }
        reported = now
        report?(now)
    }
}

private extension UIView {
    /// Whether a text input of this view or below it has the keyboard.
    var hasTextInputInFocus: Bool {
        (isFirstResponder && self is UITextInput) || subviews.contains { $0.hasTextInputInFocus }
    }
}
