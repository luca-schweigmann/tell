import AVFAudio
import Foundation
import Speech
import TellShared

/// Short-lived, settings-keyed process cache for the keyboard's Apple Speech setup: the
/// resolved language and the fact that its model was installed. Only confirmed answers are
/// stored; a failed lookup or a model that is not installed is asked again next time. Keys
/// carry the settings fingerprint, so changing the dictation language, the keyboard's language,
/// the preferred languages or `speechModuleFailed` is a miss at once, and every entry expires.
@available(iOS 26.0, *)
actor AppleSpeechResolutionCache {
    private struct Entry: Sendable {
        let language: SpeechLanguage
        let expiresAt: Date
    }

    static let shared = AppleSpeechResolutionCache()
    private let lifetime: TimeInterval
    private let now: @Sendable () -> Date
    private var languages: [String: Entry] = [:]
    private var installed: [String: Date] = [:]

    init(lifetime: TimeInterval = 120, now: @escaping @Sendable () -> Date = { Date() }) {
        self.lifetime = lifetime
        self.now = now
    }

    /// The cached language for `key`, or the provider's answer when absent or expired. A nil
    /// answer is never stored.
    func resolved(for key: String, provider: @escaping @Sendable () async -> SpeechLanguage?) async -> SpeechLanguage? {
        if let cached = cachedLanguage(for: key) { return cached }
        guard let language = await provider() else { return nil }
        store(language, for: key)
        return language
    }

    /// The cached installed status for `key`, or the provider's answer when absent or expired.
    /// Only `.installed` is stored: downloadable, unsupported and failed lookups ask again.
    func availability(
        for key: String,
        provider: @escaping @Sendable () async -> SpeechModelInstall.Availability
    ) async -> SpeechModelInstall.Availability {
        if cachedInstalled(for: key) { return .installed }
        let status = await provider()
        if status == .installed { storeInstalled(for: key) }
        return status
    }

    func cachedLanguage(for key: String) -> SpeechLanguage? {
        let current = now()
        prune(current)
        guard let entry = languages[key], entry.expiresAt > current else {
            languages.removeValue(forKey: key)
            return nil
        }
        return entry.language
    }

    func store(_ language: SpeechLanguage, for key: String) {
        let current = now()
        prune(current)
        languages[key] = Entry(language: language, expiresAt: current.addingTimeInterval(lifetime))
    }

    func cachedInstalled(for key: String) -> Bool {
        let current = now()
        prune(current)
        guard let expires = installed[key], expires > current else {
            installed.removeValue(forKey: key)
            return false
        }
        return true
    }

    func storeInstalled(for key: String) {
        let current = now()
        prune(current)
        installed[key] = current.addingTimeInterval(lifetime)
    }

    func invalidateInstalled(for key: String) {
        installed.removeValue(forKey: key)
    }

    private func prune(_ current: Date) {
        languages = languages.filter { $0.value.expiresAt > current }
        installed = installed.filter { $0.value > current }
    }
}

/// The languages Apple Speech transcribes on this iPhone, shared by the app and in-keyboard
/// dictation so both pick the same language and the same downloaded model.
@available(iOS 26.0, *)
nonisolated enum AppleSpeechLanguages {
    /// A key for the speech caches, changing as soon as any input that changes the resolved
    /// language changes: Settings › Dictation language, the keyboard's followed language,
    /// `Locale.preferredLanguages`, the current locale and `speechModuleFailed` / unavailable.
    static func cacheFingerprint(
        settings: LanguageSettings,
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier,
        now: Date = Date()
    ) -> String {
        let explicit = settings.dictationLanguage ?? ""
        let keyboard = settings.keyboardDictationLanguage(preferred: preferred) ?? ""
        return "d=\(explicit)\u{1F}k=\(keyboard)\u{1F}p=\(preferred.joined(separator: ","))"
            + "\u{1F}c=\(current)\u{1F}f=\(settings.speechModuleFailureFingerprint(now: now))"
            + "\u{1F}u=\(settings.unavailableFingerprint(now: now))"
    }

    static func cacheKey(fingerprint: String, language: SpeechLanguage? = nil) -> String {
        guard let language else { return "language\u{1F}\(fingerprint)" }
        return "asset\u{1F}\(fingerprint)\u{1F}\(language.identifier)\u{1F}\(language.module.rawValue)"
    }

    /// The language dictation uses: Settings › Dictation language, else the keyboard's
    /// language Automatic follows (`LanguageSettings.keyboardDictationLanguage`), else
    /// Automatic. Records the result in the App Group for the keyboard layout and translation.
    /// Resolved answers are cached in-process for a short time, keyed by the settings that
    /// determine them; a nil answer is never cached.
    static func resolve(
        settings: LanguageSettings = LanguageSettings(),
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async -> SpeechLanguage? {
        let key = cacheKey(fingerprint: cacheFingerprint(settings: settings, preferred: preferred, current: current))
        let cache = AppleSpeechResolutionCache.shared
        let picked: SpeechLanguage?
        if let cached = await cache.cachedLanguage(for: key) {
            picked = cached
        } else {
            let explicit = settings.dictationLanguage ?? settings.keyboardDictationLanguage(preferred: preferred)
            picked = await pick(explicit: explicit, settings: settings, preferred: preferred, current: current)
            if let picked {
                await cache.store(picked, for: key)
            }
        }
        if let picked, settings.resolvedDictationLanguage != picked.identifier {
            settings.resolvedDictationLanguage = picked.identifier
        }
        if settings.dictationLanguage == nil, settings.keyboardDictationLanguage(preferred: preferred) == nil,
           let picked, settings.automaticDictationLanguage != picked.identifier {
            settings.automaticDictationLanguage = picked.identifier
        }
        return picked
    }

    /// What Automatic picks on this iPhone, whatever the setting says. Records it for the
    /// keyboard's language switch.
    static func automatic(
        settings: LanguageSettings = LanguageSettings(),
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async -> SpeechLanguage? {
        let picked = await pick(explicit: nil, settings: settings, preferred: preferred, current: current)
        if let picked, settings.automaticDictationLanguage != picked.identifier {
            settings.automaticDictationLanguage = picked.identifier
        }
        return picked
    }

    private static func pick(
        explicit: String?,
        settings: LanguageSettings,
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async -> SpeechLanguage? {
        await SpeechLanguagePicker.pick(
            explicit: explicit,
            candidates: SpeechLanguagePicker.automaticCandidates(
                preferred: preferred,
                current: current
            ),
            speech: { locale in
                guard SpeechTranscriber.isAvailable,
                      let found = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
                // Its model wouldn't install lately: `DictationTranscriber`'s, if it has one.
                guard !settings.speechModuleFailed(found.identifier(.bcp47)) else { return nil }
                return found
            },
            dictation: { locale in
                await DictationTranscriber.supportedLocale(equivalentTo: locale)
            },
            skip: { settings.isUnavailable($0.identifier(.bcp47)) }
        )
    }

    /// Whether neither module lists a single language here: Speech not answering (in a
    /// keyboard, say), which isn't Speech lacking the iPhone's language.
    static func listsNone() async -> Bool {
        if SpeechTranscriber.isAvailable, !(await SpeechTranscriber.supportedLocales).isEmpty {
            return false
        }
        return (await DictationTranscriber.supportedLocales).isEmpty
    }

    /// Every language either module transcribes, sorted by name. Records the list for
    /// the keyboard's language switch.
    static func options(
        display: Locale = .current,
        settings: LanguageSettings = LanguageSettings()
    ) async -> [SpeechLanguageOption] {
        var identifiers: [String] = []
        var seen = Set<String>()
        let speech = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : []
        for locale in speech + (await DictationTranscriber.supportedLocales) {
            let identifier = locale.identifier(.bcp47)
            if seen.insert(identifier).inserted {
                identifiers.append(identifier)
            }
        }
        if !identifiers.isEmpty, settings.supportedDictationLanguages != identifiers {
            settings.supportedDictationLanguages = identifiers
        }
        return identifiers
            .map {
                SpeechLanguageOption(id: $0, name: SpeechLanguagePicker.displayName(for: $0, in: display))
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Apple Speech's model downloads, for the app and in-keyboard dictation alike.
@available(iOS 26.0, *)
nonisolated enum AppleSpeechAssets {
    /// Installs `language`'s model (`SpeechModelInstall`: `SpeechTranscriber`, then
    /// `DictationTranscriber`) and returns the language it installed. When neither installs,
    /// the error names what Automatic picks instead, to offer or to say it switched.
    static func install(
        _ language: SpeechLanguage,
        settings: LanguageSettings = LanguageSettings(),
        setsAside: Bool = true,
        log: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> SpeechLanguage {
        let fingerprint = AppleSpeechLanguages.cacheFingerprint(settings: settings)
        if await isInstalledCached(language, fingerprint: fingerprint) {
            settings.clearUnavailable(language.identifier)
            settings.clearKeyboardNeedsHex()
            settings.clearFailureStrikes(language.identifier, speechModule: language.module == .speech)
            return language
        }
        do {
            let installed = try await SpeechModelInstall.run(
                language,
                steps: steps(fingerprint: fingerprint),
                settings: settings,
                setsAside: setsAside,
                stallLimit: .seconds(60),
                log: log,
                progress: progress
            )
            settings.clearUnavailable(language.identifier)
            return installed
        } catch var unavailable as SpeechModelUnavailable {
            unavailable.automatic = settings.dictationLanguage == nil && settings.keyboardDictationLanguage() == nil
            if unavailable.reason == .notOnThisIPhone,
               let next = await AppleSpeechLanguages.automatic(settings: settings),
               next.languageCode != language.languageCode {
                unavailable.fallback = next.identifier
            }
            throw unavailable
        }
    }

    /// Whether `language`'s model is already installed. A confirmed `.installed` is cached for
    /// a short time under the settings fingerprint; other answers and errors are asked again.
    static func status(
        for language: SpeechLanguage,
        settings: LanguageSettings = LanguageSettings(),
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async -> SpeechModelInstall.Availability {
        let fingerprint = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: preferred, current: current
        )
        return await status(for: language, fingerprint: fingerprint)
    }

    static func status(for language: SpeechLanguage, fingerprint: String) async -> SpeechModelInstall.Availability {
        let key = AppleSpeechLanguages.cacheKey(fingerprint: fingerprint, language: language)
        let cache = AppleSpeechResolutionCache.shared
        if await cache.cachedInstalled(for: key) { return .installed }
        let status: SpeechModelInstall.Availability
        switch await AssetInventory.status(forModules: [AppleSpeechModule(language).module]) {
        case .installed: status = .installed
        case .unsupported: status = .unsupported
        default: status = .downloadable
        }
        if status == .installed {
            await cache.storeInstalled(for: key)
        }
        return status
    }

    static func isInstalledCached(_ language: SpeechLanguage, fingerprint: String) async -> Bool {
        await AppleSpeechResolutionCache.shared.cachedInstalled(
            for: AppleSpeechLanguages.cacheKey(fingerprint: fingerprint, language: language)
        )
    }

    static func isInstalled(
        _ language: SpeechLanguage,
        settings: LanguageSettings = LanguageSettings(),
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async -> Bool {
        (await status(for: language, settings: settings, preferred: preferred, current: current)) == .installed
    }

    /// Forget a cached `.installed` after a transcription failed with it, so the next attempt
    /// asks Apple's asset inventory again instead of trusting a released model.
    static func invalidateInstalled(
        _ language: SpeechLanguage,
        settings: LanguageSettings = LanguageSettings(),
        preferred: [String] = Locale.preferredLanguages,
        current: String = Locale.current.identifier
    ) async {
        let fingerprint = AppleSpeechLanguages.cacheFingerprint(
            settings: settings, preferred: preferred, current: current
        )
        let key = AppleSpeechLanguages.cacheKey(fingerprint: fingerprint, language: language)
        await AppleSpeechResolutionCache.shared.invalidateInstalled(for: key)
    }

    static func steps(fingerprint: String) -> SpeechModelInstall.Steps {
        SpeechModelInstall.Steps(
            dictationEquivalent: { locale in
                await DictationTranscriber.supportedLocale(equivalentTo: locale)
            },
            status: { language in
                await AppleSpeechAssets.status(for: language, fingerprint: fingerprint)
            },
            download: { language, progress in
                let module = AppleSpeechModule(language)
                await reserve(language.locale)
                guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module.module]) else {
                    return
                }
                let watched = request.progress
                let monitor = Task {
                    while !Task.isCancelled {
                        progress(watched.fractionCompleted)
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
                defer { monitor.cancel() }
                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    watched.cancel()
                }
            },
            isOnline: { await SpeechModelInstall.isOnline() }
        )
    }

    /// Reserves `locale`'s assets, first releasing others when Hex already holds
    /// `AssetInventory.maximumReservedLocales` (each language picked in the keyboard reserves
    /// one, and the limit shrinks with free storage). Best effort: without a reservation the
    /// download still runs, or fails with its own reason.
    static func reserve(_ locale: Locale) async {
        let key = locale.identifier(.bcp47)
        var reserved = await AssetInventory.reservedLocales
        guard !reserved.contains(where: { $0.identifier(.bcp47) == key }) else { return }
        let limit = AssetInventory.maximumReservedLocales
        while reserved.count >= max(1, limit), let oldest = reserved.first {
            reserved.removeFirst()
            _ = await AssetInventory.release(reservedLocale: oldest)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }
}

/// One word Apple Speech heard: what it says, when it was said, and how sure it was (0…1).
nonisolated struct AppleSpeechWord: Equatable, Sendable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    let confidence: Double

    /// The same word with a punctuation run's characters appended, its end stretched to cover
    /// them. A run Apple gave no time range for adds its characters and no time.
    func appending(_ characters: String, endingAt end: TimeInterval?) -> AppleSpeechWord {
        AppleSpeechWord(
            text: text + characters,
            start: start,
            end: max(self.end, end ?? self.end),
            confidence: confidence
        )
    }
}

@available(iOS 26.0, *)
nonisolated extension AppleSpeechWord {
    /// The words of one Apple Speech result: one per timed run, with the run's raw characters
    /// (its leading whitespace included) and its audio time range and transcription
    /// confidence. A run with no letters or numbers, and any run without a usable time range,
    /// keeps its characters on the word before it; such a run before the first word waits
    /// for it.
    static func words(in text: AttributedString) -> [AppleSpeechWord] {
        var words: [AppleSpeechWord] = []
        var prefix = ""
        for run in text.runs {
            let characters = String(text[run.range].characters)
            guard !characters.isEmpty else { continue }
            let hasLetterOrNumber = characters.contains { $0.isLetter || $0.isNumber }
            if let range = run.audioTimeRange {
                let start = range.start.seconds
                let end = range.end.seconds
                if start.isFinite, end.isFinite, end >= start {
                    let confidence = min(1, max(0, run.transcriptionConfidence ?? 0.5))
                    if hasLetterOrNumber {
                        words.append(
                            AppleSpeechWord(
                                text: prefix + characters,
                                start: max(0, start),
                                end: max(0, end),
                                confidence: confidence
                            )
                        )
                        prefix = ""
                    } else if !words.isEmpty {
                        words[words.count - 1] = words[words.count - 1].appending(
                            characters,
                            endingAt: max(0, end)
                        )
                    } else {
                        prefix += characters
                    }
                    continue
                }
            }
            // No time range, or one that can't be placed: keep the characters on the word
            // before it, or wait for the first one.
            if !words.isEmpty {
                words[words.count - 1] = words[words.count - 1].appending(characters, endingAt: nil)
            } else {
                prefix += characters
            }
        }
        return words
    }
}

/// One final `SpeechTranscriber` result as its text and timed words, so the live single-pass
/// finalizer runs the same checks as the file pass without carrying `AttributedString` across
/// actors.
nonisolated struct AppleSpeechSegment: Sendable {
    let text: String
    let words: [AppleSpeechWord]
}

/// One dictation's Apple Speech module: `SpeechTranscriber` or `DictationTranscriber`.
@available(iOS 26.0, *)
nonisolated enum AppleSpeechModule {
    /// With the language it transcribes in.
    case speech(SpeechTranscriber, Locale)
    case dictation(DictationTranscriber)

    init(_ language: SpeechLanguage) {
        switch language.module {
        case .speech:
            // `.transcription`'s options, plus the word times and confidences `finalText` checks.
            self = .speech(SpeechTranscriber(
                locale: language.locale,
                transcriptionOptions: [],
                reportingOptions: [],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            ), language.locale)
        case .dictation:
            // Punctuated, without the short-form hint: dictations run up to a minute.
            self = .dictation(DictationTranscriber(locale: language.locale, preset: .longDictation))
        }
    }

    var module: any SpeechModule {
        switch self {
        case .speech(let transcriber, _): transcriber
        case .dictation(let transcriber): transcriber
        }
    }

    var name: String {
        switch self {
        case .speech: "SpeechTranscriber"
        case .dictation: "DictationTranscriber"
        }
    }

    /// The final results joined (`SpeechSegments.joined`), once the analyzer has finished the
    /// file, without words the model made up for `audioURL`'s noise (`InventedWords`). Empty when
    /// nothing was said; `SpeechCheck.notUnderstood` when something was but only an invented
    /// word or punctuation came back.
    func finalText(of audioURL: URL) async throws -> String {
        switch self {
        case .speech(let transcriber, let locale):
            var segments: [AppleSpeechSegment] = []
            for try await result in transcriber.results where result.isFinal {
                segments.append(AppleSpeechSegment(
                    text: String(result.text.characters),
                    words: AppleSpeechWord.words(in: result.text)
                ))
            }
            return try await Self.finalText(speechSegments: segments, locale: locale, audioURL: audioURL)
        case .dictation(let transcriber):
            var segments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                segments.append(String(result.text.characters))
            }
            return try await Self.finalText(dictationSegments: segments, audioURL: audioURL)
        }
    }

    /// The same final checks for segments the live single-pass transcriber already collected.
    static func finalText(
        speechSegments: [AppleSpeechSegment],
        locale: Locale,
        audioURL: URL
    ) async throws -> String {
        let (segments, dropped) = Self.withoutInvented(speechSegments, locale: locale, audioURL: audioURL)
        return try await Self.checked(segments: segments, dropped: dropped, audioURL: audioURL)
    }

    /// The same final checks for `DictationTranscriber` segments collected live.
    static func finalText(dictationSegments: [String], audioURL: URL) async throws -> String {
        try await Self.checked(segments: dictationSegments, dropped: false, audioURL: audioURL)
    }

    private static func checked(segments: [String], dropped: Bool, audioURL: URL) async throws -> String {
        let joined = SpeechSegments.joined(segments)
        let dropped = dropped || SpeechCheck.isOnlyPunctuation(joined)
        let text = await SpeechCheck.heard(joined, in: audioURL)
        // Only an invented word or punctuation, yet something can be heard (a short "Gut."): keep the recording.
        if text.isEmpty, dropped, !(await SpeechCheck.isSilent(audioURL)) {
            throw await SpeechCheck.notUnderstood(audioURL)
        }
        return text
    }

    /// `segments` as text, without the words `InventedWords` finds no sound for.
    private static func withoutInvented(_ segments: [AppleSpeechSegment], locale: Locale, audioURL: URL) -> ([String], dropped: Bool) {
        let words = segments.map(\.words)
        let all = words.flatMap { $0 }
        let kept = withoutInvented(all, locale: locale, audioURL: audioURL).indices
        guard kept.count < all.count else { return (segments.map(\.text), false) }
        var start = 0
        return (words.map { segment in
            defer { start += segment.count }
            return segment.indices.filter { kept.contains(start + $0) }.map { segment[$0].text }.joined()
        }, true)
    }

    /// `words` without those at the start nobody said, and without the same one again at the very
    /// end. Apple's German model is the one that makes them up (54 of 70 noise recordings, and
    /// before whispered sentences), and its times cover the word. In other languages a real first
    /// word's time can end just before its sound, so the recording must stay quiet a little longer
    /// before a word counts as made up.
    static func withoutInvented(_ words: [AppleSpeechWord], locale: Locale, audioURL: URL) -> ArraySlice<AppleSpeechWord> {
        let timed = words.map { InventedWords.Word(start: $0.start, end: $0.end, confidence: $0.confidence, text: $0.text) }
        lazy var audio = InventedWords.Audibility(url: audioURL)
        let leading = InventedWords.leading(timed, quietAfter: quietAfterInvented(locale), in: audio)
        let repeated = InventedWords.repeatedAtEnd(timed, leading: leading, in: audio)
        return words.dropFirst(leading).dropLast(repeated ? 1 : 0)
    }

    static func quietAfterInvented(_ locale: Locale) -> Double {
        locale.language.languageCode == .german ? 0 : 0.3
    }
}

/// How one dictation's final results become its transcript.
nonisolated enum SpeechSegments {
    /// `segments` back to back, as Apple writes them, except between two in Chinese or
    /// Japanese where the first ends without a mark: `SpeechTranscriber` cuts a Chinese
    /// dictation at a pause of about 1.5 s or more and leaves the cut unpunctuated
    /// ("其实我一直在想" + "要不要换一份工作"), which back to back reads as one run-on clause.
    /// A comma goes there ("，", or "、" beside kana), the mark Apple's
    /// `DictationTranscriber` writes for the same pause. Never a full stop: a pause is no
    /// sentence end.
    static func joined(_ segments: [String]) -> String {
        var transcript = ""
        for segment in segments {
            if let last = transcript.last(where: { !$0.isWhitespace }),
               let first = segment.first(where: { !$0.isWhitespace }),
               isWritten(last), isWritten(first) {
                transcript = String(transcript.reversed().drop(while: \.isWhitespace).reversed())
                let kana = (transcript + segment).contains(where: isKana)
                transcript += kana ? "、" : "，"
                transcript += String(segment.drop(while: \.isWhitespace))
            } else {
                transcript += segment
            }
        }
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A Chinese or Japanese character, not punctuation.
    private static func isWritten(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x3041...0x30FF).contains(scalar) && scalar != 0x30FB // kana, not "・"
            || (0x3400...0x4DBF).contains(scalar)
            || (0x4E00...0x9FFF).contains(scalar)
            || (0xF900...0xFAFF).contains(scalar)
            || (0x20000...0x3134F).contains(scalar)
    }

    private static func isKana(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x3041...0x30FA).contains(scalar)
    }
}

/// What Apple Speech's `AnalysisContext` is fed, shared by the live and file paths: the user's
/// own vocabulary and learned fixes first, then general terms from the field before the cursor,
/// deduplicated and capped at Apple's 100 contextual strings. Nothing here is personal to one
/// user, and every step is best effort so a context can never delay or fail a recording.
nonisolated enum AppleSpeechContext {
    static let maxTermCount = CustomVocabularySettings.maxTermCount
    static let maxTermLength = CustomVocabularySettings.maxTermLength
    /// Only the end of a long field matters, nearest the cursor.
    static let maxContextCharacters = 2_000

    static func contextualStrings(
        contextBeforeInput: String?,
        vocabulary: [String],
        corrections: [DictationCorrection]
    ) -> [String] {
        let terms = DictationCorrections.recognitionHints(
            vocabulary: CustomVocabularySettings.sanitize(vocabulary),
            corrections: corrections
        )
        return contextualStrings(contextBeforeInput: contextBeforeInput, hints: terms)
    }

    static func contextualStrings(contextBeforeInput: String?, hints: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.count < maxTermCount, !term.isEmpty, term.count <= maxTermLength else { return }
            let key = VocabularySpelling.normalizedKey(term)
            guard key.count >= 2, seen.insert(key).inserted else { return }
            result.append(term)
        }
        hints.forEach(add)
        for term in cursorTerms(from: contextBeforeInput) where result.count < maxTermCount {
            add(term)
        }
        return result
    }

    /// Terms ready for an `AnalysisContext`: trimmed, deduplicated by spelling key, capped at 100.
    static func sanitized(_ terms: [String]) -> [String] {
        contextualStrings(contextBeforeInput: nil, hints: terms)
    }

    /// Distinct words from the end of the field before the cursor, nearest the cursor first.
    static func cursorTerms(from context: String?) -> [String] {
        guard let context, !context.isEmpty else { return [] }
        let suffix = String(context.suffix(maxContextCharacters))
        var words: [String] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "-'’"))
            if !trimmed.isEmpty { words.append(trimmed) }
            current = ""
        }
        for character in suffix {
            if character.isLetter || character.isNumber
                || character == "-" || character == "'" || character == "’" {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        var seen = Set<String>()
        var result: [String] = []
        for word in words.reversed() {
            guard result.count < maxTermCount, word.count <= maxTermLength else { continue }
            let key = VocabularySpelling.normalizedKey(word)
            guard key.count >= 2, seen.insert(key).inserted else { continue }
            result.append(word)
        }
        return result
    }

    /// Best effort: a failed or slow setContext never delays or fails the dictation.
    @available(iOS 26.0, *)
    static func apply(_ terms: [String], to analyzer: SpeechAnalyzer) async {
        let strings = sanitized(terms)
        guard !strings.isEmpty else { return }
        let context = AnalysisContext()
        context.contextualStrings[.general] = strings
        try? await analyzer.setContext(context)
    }
}
