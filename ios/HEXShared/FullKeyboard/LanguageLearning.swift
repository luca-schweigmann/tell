import Foundation

/// The language learned fixes are tagged with.
nonisolated enum LanguageLearning {
    /// The code a dictation's fixes are kept under: its base language, so English heard in
    /// the US and in the UK stays one list ("en" for "en-US" and "en-GB").
    static func dictationCode(_ identifier: String?) -> String? {
        guard let identifier else { return nil }
        return Locale(identifier: identifier).language.languageCode?.identifier ?? identifier
    }
}
