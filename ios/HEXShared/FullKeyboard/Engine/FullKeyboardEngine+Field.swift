import UIKit

/// The one edit notification: kept beside the engine like the trackpad's own code so
/// `FullKeyboardEngine.swift` stays readable.
@MainActor
extension FullKeyboardEngine {
    func didEdit() {
        suggestionSpaceBefore = nil
        swipeRetries.edited()
        refreshAutoCapitalization()
        refreshSuggestions()
        onEdit?()
    }
}
