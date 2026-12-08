import UIKit
@testable import Tell

/// A plain host text field the keyboard engine types into.
@MainActor
class FixtureTextTarget: KeyboardTextTarget {
    private(set) var text: String
    private(set) var cursorIndex: Int
    let keyboardAppearance: UIKeyboardAppearance?
    var autocapitalizationType: UITextAutocapitalizationType? = .sentences
    var autocorrectionType: UITextAutocorrectionType? = .default
    var keyboardType: UIKeyboardType? = .default
    var returnKeyType: UIReturnKeyType? = .default
    var enablesReturnKeyAutomatically: Bool? = false
    var smartQuotesType: UITextSmartQuotesType?
    var smartDashesType: UITextSmartDashesType?
    var isSecureTextEntry: Bool?
    var textContentType: UITextContentType?
    var selectedText: String?
    var documentIdentifier: UUID?
    /// Simulates a host whose window reports no text after the cursor.
    var hidesAfterText = false

    init(text: String = "", appearance: UIKeyboardAppearance? = nil) {
        self.text = text
        self.cursorIndex = text.count
        keyboardAppearance = appearance
    }

    var documentContextBeforeInput: String? {
        let clamped = max(0, min(text.count, cursorIndex))
        let idx = text.index(text.startIndex, offsetBy: clamped)
        return String(text[..<idx])
    }

    var documentContextAfterInput: String? {
        hidesAfterText ? nil : String(text.dropFirst(max(0, min(text.count, cursorIndex))))
    }

    var hasText: Bool { !text.isEmpty }

    func insertText(_ inserted: String) {
        let clamped = max(0, min(text.count, cursorIndex))
        let idx = text.index(text.startIndex, offsetBy: clamped)
        text.insert(contentsOf: inserted, at: idx)
        cursorIndex = clamped + inserted.count
    }

    func deleteBackward() {
        let clamped = max(0, min(text.count, cursorIndex))
        guard clamped > 0 else { return }
        let removeIdx = text.index(text.startIndex, offsetBy: clamped - 1)
        text.remove(at: removeIdx)
        cursorIndex = clamped - 1
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursorIndex = max(0, min(text.count, cursorIndex + offset))
    }
}
