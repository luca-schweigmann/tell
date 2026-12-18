import UIKit

/// Whether the keyboard under Tell's own text field is a third-party keyboard extension, read only
/// through public UIKit: the first responder (found with `sendAction(_:to:nil…)`) and its
/// `UIResponder.textInputMode`. Apple's keyboards are `UIKeyboardInputMode`, extensions
/// `UIKeyboardExtensionInputMode` (the same class-name rule as `KeyboardInputModes`).
///
/// Needed because Tell's keyboard without Full Access can't write to the shared App Group:
/// it sits right there, yet `KeyboardBridge.isKeyboardShown()` and the Full Access report never arrive.
@MainActor
enum KeyboardExtensionProbe {
    static func thirdPartyKeyboardActive() -> Bool {
        guard let mode = currentFirstResponder()?.textInputMode else { return false }
        return isExtension(className: NSStringFromClass(type(of: mode)))
    }

    nonisolated static func isExtension(className: String) -> Bool {
        className.contains("Extension")
    }

    private static func currentFirstResponder() -> UIResponder? {
        FirstResponderCapture.current = nil
        UIApplication.shared.sendAction(#selector(UIResponder.tell_captureFirstResponder(_:)), to: nil, from: nil, for: nil)
        defer { FirstResponderCapture.current = nil }
        return FirstResponderCapture.current
    }
}

@MainActor
private enum FirstResponderCapture {
    static weak var current: UIResponder?
}

extension UIResponder {
    /// Sent to `nil`, UIKit delivers it to the first responder: the public way to find it.
    @MainActor @objc fileprivate func tell_captureFirstResponder(_ sender: Any?) {
        FirstResponderCapture.current = self
    }
}
