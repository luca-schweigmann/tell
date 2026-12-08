import UIKit

/// Hands a key's own touches to UIKit's `handleInputModeList(from:with:)` as its real events, as
/// Apple documents: a tap switches to the next keyboard, a hold (0.2 s) or a slide up opens the
/// list, and lifting over the list picks that keyboard. The full keyboard's globe and Code from
/// Messages chip and the dictation bar's globe all go through here.
///
/// Where a tap must not switch keyboards (`alwaysHoldsBackTap`), a lift on the key that never
/// left it isn't passed on, so UIKit's hold opens the list instead.
@MainActor
final class InputModeListTouch {
    /// This touch went off the key before lifting.
    private var leftKey = false

    /// `alwaysHoldsBackTap`: a tap opens the list (Code from Messages, where the next keyboard
    /// could be Emoji); otherwise a tap switches to the next keyboard.
    func forward(_ sender: UIView, with event: UIEvent, to controller: UIInputViewController, alwaysHoldsBackTap: Bool = false) {
        if let touch = event.touches(for: sender)?.first {
            let holdsBackTap = alwaysHoldsBackTap
            let onKey = sender.bounds.contains(touch.location(in: sender))
            if touch.phase == .began { leftKey = false }
            if touch.phase == .moved, !onKey { leftKey = true }
            guard Self.passes(phase: touch.phase, onKey: onKey, leftKey: leftKey, appleKeyboardSplits: holdsBackTap) else { return }
        }
        controller.handleInputModeList(from: sender, with: event)
    }

    static func passes(phase: UITouch.Phase, onKey: Bool, leftKey: Bool, appleKeyboardSplits: Bool) -> Bool {
        !(appleKeyboardSplits && phase == .ended && onKey && !leftKey)
    }
}

