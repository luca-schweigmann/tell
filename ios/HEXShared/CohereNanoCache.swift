import TellShared
import Foundation

nonisolated struct SpeechModelFile: Sendable, Equatable {
    let path: String
    let size: Int64
    let sha256: String
}

/// Cohere Transcribe 2 Nano's raw text, as the app and the keyboard both take it.
nonisolated enum CohereTranscriptText {
    /// One chunk's transcript without a pair of quotes wrapping all of it. The model sometimes
    /// puts a whole dictation in quotation marks nobody said, and this is its raw text: a
    /// quotation the person did dictate is still the words for the marks, which turn into marks
    /// further on (`SpokenPunctuation`). Half a pair, a pair with nothing inside, and quotes
    /// around only part of it ("„Ja“, sagte er, „nein“") stay.
    static func unwrapped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, let open = trimmed.first, let close = trimmed.last,
              wrappingPairs.contains(where: { $0.open == open && $0.close == close }) else { return trimmed }
        let inner = trimmed.dropFirst().dropLast()
        // The same marks inside: the first one closes before the end, so no pair wraps it all.
        guard !inner.contains(open), !inner.contains(close) else { return trimmed }
        let words = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? trimmed : words
    }

    /// Straight, English and German quotation marks.
    private static let wrappingPairs: [(open: Character, close: Character)] = [
        ("\"", "\""), ("\u{201C}", "\u{201D}"), ("\u{201E}", "\u{201C}"),
    ]
}

/// Read-only metadata for both the downloader and keyboard. No transfer or compilation.
nonisolated enum CohereNanoCache {
    static let folderName = "cohere-transcribe-2.0-nano-coreml"
    static let encoderFolder = "q8"
    static let decoderFolder = "f16"
    /// Written before the first byte arrives and removed once every file passed its digest: a
    /// folder that still has it is never loaded, however far it got.
    static let downloadingMarker = ".downloading"

    /// What FluidAudio's `CoherePipeline` reads, with the sizes and SHA-256 digests at `revision`.
    static let files: [SpeechModelFile] = [
        SpeechModelFile(path: "q8/cohere_encoder.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "c150fc09c261bf8463ba41155267c03c19dbf2be7312077f32c618e26aee574d"),
        SpeechModelFile(path: "q8/cohere_encoder.mlmodelc/coremldata.bin", size: 540,
             sha256: "576fc238202d7677759121887a2fc97c904a330cafc08d40dbf77b4d83608769"),
        SpeechModelFile(path: "q8/cohere_encoder.mlmodelc/metadata.json", size: 2_869,
             sha256: "f8514a5765b65fcb6851df62365d1d93b1f2399b587834039532d6e4bf3ee5de"),
        SpeechModelFile(path: "q8/cohere_encoder.mlmodelc/model.mil", size: 1_301_280,
             sha256: "2b6bcd7b39131ff3b87268781fdcaa14a8c13cef2fd6cb8b48500e23be20c5b8"),
        SpeechModelFile(path: "q8/cohere_encoder.mlmodelc/weights/weight.bin", size: 359_977_728,
             sha256: "6c7432dab450c7ada136c3b7efaceaac68cbddfba32c0cf664b07e79c8229475"),
        SpeechModelFile(path: "f16/cohere_decoder_cache_external_v3.mlmodelc/analytics/coremldata.bin", size: 243,
             sha256: "59e1059c7766ca10b1bb9117628781d57bbce5109e99dd43a8bef008ddcc62ad"),
        SpeechModelFile(path: "f16/cohere_decoder_cache_external_v3.mlmodelc/coremldata.bin", size: 1_127,
             sha256: "4aee9019bf9be03b38543480feb7a76e01a415762bd96474f8f2f591705dd277"),
        SpeechModelFile(path: "f16/cohere_decoder_cache_external_v3.mlmodelc/metadata.json", size: 8_727,
             sha256: "2b0cea92a591f7870656c67c443da500fd7fcaae1cdb9988f09d077533e8cf45"),
        SpeechModelFile(path: "f16/cohere_decoder_cache_external_v3.mlmodelc/model.mil", size: 198_499,
             sha256: "664cb97f69c9385d15f3fec2d14dea3fb67bd0d69fed42cbcc83d88182a34d4f"),
        SpeechModelFile(path: "f16/cohere_decoder_cache_external_v3.mlmodelc/weights/weight.bin", size: 167_981_120,
             sha256: "466109cd7329c4c821a9dcd6fe100280aa07a64c7f2882a40788243d6403417f"),
        SpeechModelFile(path: "f16/vocab.json", size: 322_131,
             sha256: "43439bf10b6818ed8df748a119abd0c8bd8d4d783baf5fa470d3a16903311076"),
    ]

    static var directory: URL {
        SpeechModelStore.root.appendingPathComponent(folderName, isDirectory: true)
    }

    /// Every file at its full size and no `.downloading` marker left.
    static func hasCachedModel(in directory: URL = directory, files: [SpeechModelFile] = files) -> Bool {
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent(downloadingMarker).path)
            && files.allSatisfy {
                let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent($0.path).path)
                return (attributes?[.size] as? NSNumber)?.int64Value == $0.size
            }
    }

}

/// Which transcript Cohere writes: `clean` drops fillers and repetitions, `verbatim` keeps them.
nonisolated enum CohereTranscriptMode: String, CaseIterable, Hashable, Sendable {
    case clean
    case verbatim

    var label: String {
        switch self {
        case .clean: String(localized: "Clean")
        case .verbatim: String(localized: "Verbatim")
        }
    }

    var fluidAudio: CohereAsrConfig.TranscriptMode {
        switch self {
        case .clean: .clean
        case .verbatim: .verbatim
        }
    }
}

/// The 14 languages Cohere Transcribe 2.0 knows. Settings store one, several ("de,en"), or
/// nothing for language detection (`LanguageSelection`).
nonisolated enum CohereLanguage: String, CaseIterable, Hashable, Sendable {
    case german = "de"
    case english = "en"
    case french = "fr"
    case spanish = "es"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"
    case polish = "pl"
    case greek = "el"
    case arabic = "ar"
    case japanese = "ja"
    case chinese = "zh"
    case vietnamese = "vi"
    case korean = "ko"

    /// The language of a BCP 47 identifier ("de-DE"), or nil for one Cohere doesn't know.
    init?(identifier: String?) {
        guard let identifier,
              let code = Locale(identifier: identifier).language.languageCode?.identifier else { return nil }
        self.init(rawValue: code)
    }

    var displayName: String {
        Locale.current.localizedString(forLanguageCode: rawValue)?.localizedCapitalized ?? rawValue
    }

    var fluidAudio: CohereAsrConfig.Language? { CohereAsrConfig.Language(rawValue: rawValue) }
}

/// Settings › Dictation › Offline-Modell: Cohere Transcribe 2.0 Nano, in the App Group beside the
/// other model settings. Off by default on every iPhone so Apple Speech single-pass stays the
/// standard; it is opt-in only when the person explicitly picks the offline model.
nonisolated struct CohereNanoSettings: @unchecked Sendable {
    static let keyboardResetKey = "speechModel.cohereNano.keyboardReset"
    var keyboardReset: String { defaults?.string(forKey: Self.keyboardResetKey) ?? "" }

    static let enabledKey = "speechModel.cohereNano.enabled"
    static let transcriptModeKey = "speechModel.cohereNano.transcriptMode"
    static let languageKey = "speechModel.cohereNano.language"

    /// `UserDefaults` is thread-safe; the transcriber reads these on its own actor.
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get {
            if let choice = MobileProfiles(defaults).active?.sttEngine, choice != .standard { return choice == .cohere }
            return defaults?.object(forKey: Self.enabledKey) as? Bool ?? false
        }
        nonmutating set {
            if newValue != isEnabled {
                defaults?.set(UUID().uuidString, forKey: Self.keyboardResetKey)
            }
            defaults?.set(newValue, forKey: Self.enabledKey)
        }
    }

    var transcriptMode: CohereTranscriptMode {
        get { defaults?.string(forKey: Self.transcriptModeKey).flatMap(CohereTranscriptMode.init) ?? .clean }
        nonmutating set { defaults?.set(newValue.rawValue, forKey: Self.transcriptModeKey) }
    }

    /// The languages spoken: none is Automatic. Text in a script none of them uses isn't inserted.
    var languages: LanguageSelection {
        get {
            if let profile = MobileProfiles(defaults).active { return LanguageSelection(profile.language) }
            return LanguageSelection(defaults?.string(forKey: Self.languageKey))
        }
        nonmutating set { defaults?.set(newValue.codes.isEmpty ? nil : newValue.stored, forKey: Self.languageKey) }
    }

    /// The one language Cohere is told, or nil: it detects the language itself (none or several).
    var language: CohereLanguage? { CohereLanguage(rawValue: languages.engineLanguage) }

    /// The languages a dictation may come back in, whichever engine wrote it: the active profile's,
    /// the offline model's while that is on, else the dictation language set (Automatic: any).
    var expectedLanguages: LanguageSelection {
        if isEnabled || MobileProfiles(defaults).active != nil { return languages }
        return LanguageSelection(LanguageSettings(defaults: defaults).dictationLanguage)
    }

    /// The language (BCP 47) the steps after recognition use (formatting, lists, cleanup) while
    /// Cohere dictates, or nil while it doesn't: off, or detecting the language while the
    /// dictation language is one it doesn't know (then it would guess one of its 14).
    func dictationLanguage(wanted: String?) -> String? {
        guard isEnabled else { return nil }
        let chosen = languages.codes.compactMap(CohereLanguage.init(rawValue:))
        if let first = chosen.first {
            guard let known = CohereLanguage(identifier: wanted), chosen.contains(known) else { return first.rawValue }
            return wanted
        }
        guard let wanted else { return "en-US" }
        return CohereLanguage(identifier: wanted) == nil ? nil : wanted
    }
}
