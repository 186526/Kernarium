// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What `UndockedKeyboardReader` reports, in the window's coordinates: the
/// iPad's undocked keyboard, while it is on screen, and the top and the bottom
/// of the window between its safe areas, which a bar can be between.
struct UndockedKeyboard: Equatable {
    var frame: CGRect?
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

/// A view that reports where the iPad's undocked keyboard (floating, split
/// or detached from the bottom) is in its window (`TextBarKeyboard`). A docked
/// keyboard, and any keyboard on an iPhone, reports none: the system's safe
/// area already keeps content off it.
/// The keyboard's frame is the one its notifications carry, which the system
/// does not update when the person drags the keyboard, and the keyboard layout
/// guide's top, which follows that drag but is a band of the keyboard's height
/// at the bottom of the window until the keyboard is next dragged (after it
/// floats, after the screen turns and after a launch). A guide that is where
/// that band would be says nothing, and the notification is used; any other
/// is where the keyboard has been dragged to, which its notification does not
/// say, and then the keyboard is taken as wide as the window.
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
    /// Why the last frame may not be where the keyboard is.
    private enum Doubt {
        /// The width changed: the screen turned or the window was resized. The system moves a floating
        /// keyboard then and does not post the frame it ends at, only the ones on the way.
        case resized
        /// A text input has the focus and the keyboard reported none: a keyboard that floats reports
        /// a hide first and does not always follow it with its frame; or the keyboard went while the
        /// input kept the focus.
        case hidden
    }

    /// How long the screen must keep still before a frame in doubt is asked for again.
    private static let quiet: Duration = .milliseconds(400)
    /// How long the system has to answer that.
    private static let answer: Duration = .milliseconds(700)

    var report: ((UndockedKeyboard) -> Void)?
    /// The undocked keyboard in the screen's space, as its last notification said.
    private var screenFrame: CGRect?
    private var reported = UndockedKeyboard()
    private var observers: [NSObjectProtocol] = []
    private var width: CGFloat = 0
    /// The top of the keyboard layout guide, in the window's coordinates.
    private var guideTop: CGFloat?
    private let probe = UIView()
    private var doubt: Doubt?
    /// What the frame was in doubt about when the system was asked for it again.
    private var asked: Doubt?
    private var pending: Task<Void, Never>?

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
        pending?.cancel()
        screenFrame = nil
        doubt = nil
        asked = nil
        guard window != nil else { return }
        installProbe()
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
        let answering = asked != nil
        if answering {
            asked = nil
            pending?.cancel()
        }
        if end.width > 0, end.height > 0 {
            // A keyboard on screen: docked, which the safe area keeps content off, or not.
            screenFrame = TextBarKeyboard.undockedFrame(end, screen: window.screen.coordinateSpace.bounds)
            if doubt == .hidden { doubt = nil }
        } else if answering || window.focusedTextInput == nil {
            // The keyboard going: nobody is typing, or it was asked for its frame and has none.
            screenFrame = nil
            doubt = nil
        } else {
            doubt = .hidden
            publishWhenSettled()
            return
        }
        // While the screen turns, the frames are the system's on the way, and the placement waits.
        if doubt == nil { publish() } else { publishWhenSettled() }
    }

    /// A view the keyboard layout guide's top pulls to itself, so that its frame says where the guide is.
    private func installProbe() {
        guard probe.superview == nil else { return }
        probe.isHidden = true
        probe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(probe)
        keyboardLayoutGuide.followsUndockedKeyboard = true
        NSLayoutConstraint.activate([
            probe.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            probe.leadingAnchor.constraint(equalTo: leadingAnchor),
            probe.widthAnchor.constraint(equalToConstant: 1),
            probe.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let window else { return }
        let top = convert(probe.frame, to: window).minY
        let turned = bounds.width != width
        guard turned || top != guideTop else { return }
        // A turn, and a keyboard that is dragged, lay the view out on every frame, and each is a frame on the way.
        width = bounds.width
        guideTop = top
        if turned, screenFrame != nil, doubt == nil { doubt = .resized }
        if screenFrame != nil || doubt != nil { publishWhenSettled() }
    }

    /// A layout runs inside SwiftUI's own, which must not be asked for another from within.
    private func publishSoon() {
        Task { @MainActor [weak self] in self?.publish() }
    }

    /// Publishes once nothing has moved for a while, and asks the system for the keyboard's frame
    /// again first if it is in doubt: reloading the focused input's views makes it post its frame.
    private func publishWhenSettled() {
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.quiet)
            guard !Task.isCancelled, let self else { return }
            self.settled()
        }
    }

    private func settled() {
        unanswered()
        guard let reason = doubt else { return publish() }
        doubt = nil
        guard let input = window?.focusedTextInput else {
            // Nobody is typing, so nothing has a keyboard to be under.
            if reason == .hidden { screenFrame = nil }
            return publish()
        }
        asked = reason
        input.reloadInputViews()
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.answer)
            guard !Task.isCancelled, let self else { return }
            self.unanswered()
            self.publish()
        }
    }

    /// The system was asked for the frame and has not posted one. A keyboard that is there posts its
    /// frame when asked, so one that had reported none and still says nothing is gone. After a turn
    /// the frame stays as it was.
    private func unanswered() {
        if asked == .hidden { screenFrame = nil }
        asked = nil
    }

    /// Where the keyboard is in the window: the notification's frame, or the guide's top once it has been dragged.
    private func placedFrame(in window: UIWindow, space: UICoordinateSpace) -> CGRect? {
        guard let notified = screenFrame.map({ window.convert($0, from: space) }) else { return nil }
        // The guide is at the bottom safe area's edge when it leaves no room for a keyboard.
        guard let top = guideTop, top < window.bounds.maxY - window.safeAreaInsets.bottom - 2 else { return notified }
        let band = window.bounds.maxY - notified.height
        if abs(top - band) <= 24 { return notified }
        return CGRect(x: window.bounds.minX, y: top, width: window.bounds.width, height: notified.height)
    }

    private func publish() {
        guard let window else { return }
        let space = window.screen.coordinateSpace
        let now = UndockedKeyboard(
            frame: placedFrame(in: window, space: space), top: window.safeAreaInsets.top,
            bottom: window.bounds.height - window.safeAreaInsets.bottom)
        guard now != reported else { return }
        reported = now
        report?(now)
    }
}

private extension UIView {
    /// The text input of this view or below it that has the keyboard.
    var focusedTextInput: UIView? {
        if isFirstResponder, self is UITextInput { return self }
        for view in subviews {
            if let found = view.focusedTextInput { return found }
        }
        return nil
    }
}
