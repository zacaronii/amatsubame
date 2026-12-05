#if os(iOS)
import SwiftUI
import UIKit

/// The player's keyboard on iPhone and iPad: a UIKit view that takes the first responder and
/// reads the keys itself. SwiftUI's focus never reached the full-screen player on an iPad (the
/// window behind it kept the keyboard), so `onKeyPress` got nothing until a sheet had been
/// open; first responder doesn't depend on that.
///
/// It never takes keys from typing: it doesn't claim the first responder while a text field,
/// text view or web view has it, while `suspended` (a sheet or popup that types is open), or
/// while VoiceOver runs, and it gives it up as soon as one of those starts. Esc, Backspace and
/// Page Up/Down stay with the player's key commands, which see them first.
struct PlayerKeyCatcher: UIViewRepresentable {
    /// Something over the player takes typing (the magnifier, the subtitle search, the cheat sheet, a lookup).
    var suspended: Bool
    /// A key: its characters (Shift applied), the key, the modifiers. True when it was a shortcut.
    let onKey: (String, KeyEquivalent, EventModifiers) -> Bool

    func makeUIView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.onKey = onKey
        view.suspended = suspended
        return view
    }

    func updateUIView(_ view: KeyCatcherView, context: Context) {
        view.onKey = onKey
        view.suspended = suspended
        // The player redraws often (it follows playback): each time, the keys come back here if
        // something else took them that doesn't type (the split view behind the cover, a popup).
        view.claimIfFree()
    }

    static func dismantleUIView(_ view: KeyCatcherView, coordinator: ()) {
        if view.isFirstResponder { view.resignFirstResponder() }
    }
}

extension View {
    /// The player's keyboard (`PlayerKeyCatcher`) behind this view.
    func playerKeyCatcher(suspended: Bool, onKey: @escaping (String, KeyEquivalent, EventModifiers) -> Bool) -> some View {
        background { PlayerKeyCatcher(suspended: suspended, onKey: onKey) }
    }
}

final class KeyCatcherView: UIView {
    var onKey: ((String, KeyEquivalent, EventModifiers) -> Bool)?
    var suspended = false {
        didSet {
            guard suspended != oldValue else { return }
            if suspended { if isFirstResponder { resignFirstResponder() } } else { claimSoon() }
        }
    }
    /// Presses this view took, so their ends aren't passed on either.
    private var taken: Set<ObjectIdentifier> = []
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override var canBecomeFirstResponder: Bool { !suspended && !UIAccessibility.isVoiceOverRunning }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard window != nil else { return }
        let center = NotificationCenter.default
        // Typing ended somewhere (a search field closed): the keys come back here.
        for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification,
                     UIWindow.didBecomeKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.claimSoon() }
            })
        }
        observers.append(center.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if UIAccessibility.isVoiceOverRunning { if self.isFirstResponder { self.resignFirstResponder() } } else { self.claimSoon() }
            }
        })
        claimSoon()
    }

    /// Takes the first responder after the current update (and again a moment later, past a
    /// presentation), unless typing or VoiceOver has it.
    func claimSoon() {
        for delay in [0.0, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.claim() }
        }
    }

    func claimIfFree() { claim() }

    private func claim() {
        guard window != nil, canBecomeFirstResponder, !isFirstResponder, !Self.typingResponderActive else { return }
        becomeFirstResponder()
    }

    /// A text field, text view or web view (a lookup's page) is taking keys.
    static var typingResponderActive: Bool {
        guard let responder = UIResponder.currentFirstResponder else { return false }
        return responder is UITextInput || responder is UIKeyInput && !(responder is KeyCatcherView)
            || String(describing: type(of: responder)).contains("WKContent")
    }

    // MARK: Keys

    /// ⌘F: iOS sends it as the standard Find action to the first responder, not as a key.
    override func find(_ sender: Any?) {
        _ = onKey?("f", KeyEquivalent("f"), .command)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(find(_:)) || super.canPerformAction(action, withSender: sender)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var passed: Set<UIPress> = []
        for press in presses {
            if let key = press.key, let (characters, equivalent, modifiers) = Self.describe(key),
               onKey?(characters, equivalent, modifiers) == true {
                taken.insert(ObjectIdentifier(press))
            } else {
                passed.insert(press)
            }
        }
        if !passed.isEmpty { super.pressesBegan(passed, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let passed = presses.filter { taken.remove(ObjectIdentifier($0)) == nil }
        if !passed.isEmpty { super.pressesEnded(passed, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let passed = presses.filter { taken.remove(ObjectIdentifier($0)) == nil }
        if !passed.isEmpty { super.pressesCancelled(passed, with: event) }
    }

    /// A key as `PlayerShortcut.matching` reads it. Nil for the keys the key commands keep
    /// (Esc, Backspace, Page Up/Down) and for bare modifiers.
    static func describe(_ key: UIKey) -> (String, KeyEquivalent, EventModifiers)? {
        let named: [UIKeyboardHIDUsage: KeyEquivalent] = [
            .keyboardLeftArrow: .leftArrow, .keyboardRightArrow: .rightArrow, .keyboardUpArrow: .upArrow,
            .keyboardDownArrow: .downArrow, .keyboardSpacebar: .space,
        ]
        let kept: Set<UIKeyboardHIDUsage> = [.keyboardEscape, .keyboardDeleteOrBackspace, .keyboardPageUp, .keyboardPageDown]
        if kept.contains(key.keyCode) { return nil }
        var modifiers: EventModifiers = []
        if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
        if key.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if let equivalent = named[key.keyCode] { return (key.characters, equivalent, modifiers) }
        guard let base = key.charactersIgnoringModifiers.lowercased().first else { return nil }
        return (key.characters, KeyEquivalent(base), modifiers)
    }
}

extension UIResponder {
    private nonisolated(unsafe) static weak var found: UIResponder?

    /// The window's first responder (asked for with an action sent to nobody in particular).
    static var currentFirstResponder: UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(reportAsFirstResponder), to: nil, from: nil, for: nil)
        return found
    }

    @objc private func reportAsFirstResponder() { UIResponder.found = self }
}
#endif
