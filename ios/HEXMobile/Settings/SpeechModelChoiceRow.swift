import SwiftUI

/// Settings › Dictation › Model: the speech model the keyboard dictates with, English or
/// Multilingual. Multilingual is `MultilingualParakeetSettings` (the setting Experiments had),
/// so Hex's own dictation follows it too. English unless picked.
enum SpeechModelChoice: String, CaseIterable, Hashable {
    case english
    case multilingual
    /// Cohere Transcribe 2.0 Nano; eligible keyboards can use the same cache.
    case cohereNano

    static var current: SpeechModelChoice {
        if CohereNanoSettings().isEnabled { return .cohereNano }
        return MultilingualParakeetSettings().isEnabled ? .multilingual : .english
    }

    var label: String {
        switch self {
        case .english: String(localized: "English")
        case .multilingual: String(localized: "Multilingual")
        case .cohereNano: String(localized: "Standard (Recommended)")
        }
    }

    /// What the choice means, before anything downloads: its download, and Multilingual's
    /// languages (all 25 of `MultilingualParakeetSettings.languages` are European).
    @MainActor
    var detail: String {
        switch self {
        case .english:
            String(localized: "A \(KeyboardParakeetDownload.format(KeyboardParakeetDownload.bytes)) download on Wi-Fi")
        case .multilingual:
            String(localized: "25 European languages, even mixed in one sentence. A \(ParakeetUltraTranscriber.downloadSize) download on Wi-Fi.")
        case .cohereNano:
            String(localized: "14 languages, detected by itself. Runs on this iPhone. A \(CohereNanoDownload.downloadSize) download on Wi-Fi.")
        }
    }

    /// Picked in Settings: Multilingual downloads beside the engine Hex dictates with, on Wi-Fi
    /// or after Use mobile data; English stops that download (deleted unless complete) and gets
    /// English's model as Speech model in keyboard does. The model picked before stays, and keeps
    /// dictating English, until the new one is downloaded and has loaded once (`unpicked`).
    /// Use mobile data was for the other model's download: this one asks again.
    @MainActor
    func select() {
        guard self != Self.current else { return }
        guard self != .cohereNano else {
            DictationController.shared.setCohereNano(enabled: true)
            return
        }
        DictationController.shared.setCohereNano(enabled: false)
        SpeechModelDownloadNetwork.shared.forgetMobileData()
        MultilingualParakeetSettings().isEnabled = self == .multilingual
        DictationController.shared.multilingualParakeetChanged()
        DictationController.shared.startKeyboardParakeetDownloadIfWanted()
    }
}

extension SpeechModelChoice {
    /// The model to remove now, if any: Settings › Dictation › Model keeps only the picked one,
    /// but the other goes only once the picked one is downloaded and has loaded once (in Hex
    /// or the keyboard), so nobody is left with neither; a download that fails or stops leaves
    /// the other in place and in use. Never one Hex itself dictates with now.
    static func unpicked(
        picked: SpeechModelChoice,
        englishDownloaded: Bool,
        englishLoaded: Bool,
        multilingualDownloaded: Bool,
        multilingualLoaded: Bool,
        hexDictatesWith: KeyboardParakeetPlan.Model?
    ) -> KeyboardParakeetPlan.Model? {
        switch picked {
        case .multilingual:
            guard englishDownloaded, multilingualDownloaded, multilingualLoaded, hexDictatesWith != .parakeetV2 else { return nil }
            return .parakeetV2
        case .english:
            guard multilingualDownloaded, englishDownloaded, englishLoaded, hexDictatesWith != .parakeetUltra else { return nil }
            return .parakeetUltra
        case .cohereNano:
            // Both Parakeet models stay: they dictate whatever Cohere can't.
            return nil
        }
    }
}
