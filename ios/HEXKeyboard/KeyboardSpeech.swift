import AVFAudio
import Foundation
import os
import Speech

/// Warms one dictation's Apple Speech analyzer while the keyboard is still recording, so the
/// release only has to start it. The module and analyzer are kept together: results come from
/// the transcriber the analyzer was built with. Only one is prepared at a time, it expires
/// unused, and the keyboard discards it on cancel, memory warning or another engine.
@available(iOS 26.0, *)
actor KeyboardSpeechWarmup {
    private struct Prepared {
        let language: SpeechLanguage
        let module: AppleSpeechModule
        let analyzer: SpeechAnalyzer
        let createdAt: Date
    }

    static let shared = KeyboardSpeechWarmup()
    /// How long an unused prepared analyzer is kept before it is discarded.
    static let lifetime: TimeInterval = 30

    private var prepared: Prepared?
    private var warmTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var generation = 0

    /// Starts a new warmup generation, discarding anything earlier. The returned token keeps
    /// a caller that is still resolving the language from preparing after a cancel or a newer
    /// recording started.
    func beginPrewarm() -> Int {
        reset()
        return generation
    }

    /// Prepares an analyzer for `language` off the caller's thread, unless this warmup was
    /// cancelled or superseded meanwhile. Failures are only logged; the release builds cold.
    func warm(
        language: SpeechLanguage,
        token: Int,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        guard token == generation else { return }
        let started = Date()
        warmTask = Task { [weak self] in
            let module = AppleSpeechModule(language)
            let analyzer = SpeechAnalyzer(
                modules: [module.module],
                options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
            )
            do {
                try await analyzer.prepareToAnalyze(in: nil)
                guard !Task.isCancelled, let self else {
                    await analyzer.cancelAndFinishNow()
                    return
                }
                guard await self.adopt(
                    language: language, module: module, analyzer: analyzer, token: token
                ) else {
                    await analyzer.cancelAndFinishNow()
                    return
                }
                log(String(
                    format: "speech warmup: analyzer ready for %@ %@ in %d ms %@",
                    language.identifier, language.module.rawValue,
                    Int(Date().timeIntervalSince(started) * 1000), KeyboardProbeLog.memory()
                ))
            } catch {
                guard let self, !Task.isCancelled, await self.clearWarmTask(token: token) else { return }
                log("speech warmup: prepare failed: \(Self.describe(error))")
            }
        }
    }

    /// Stores a freshly prepared analyzer on the actor unless the warmup was superseded.
    private func adopt(
        language: SpeechLanguage,
        module: AppleSpeechModule,
        analyzer: SpeechAnalyzer,
        token: Int
    ) -> Bool {
        guard token == generation else { return false }
        warmTask = nil
        prepared = Prepared(language: language, module: module, analyzer: analyzer, createdAt: Date())
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.lifetime))
            guard !Task.isCancelled, let self else { return }
            await self.expire(token: token)
        }
        return true
    }

    /// Clears the finished warm task if it still belongs to the current generation.
    private func clearWarmTask(token: Int) -> Bool {
        guard token == generation else { return false }
        warmTask = nil
        return true
    }

    /// Uses the prepared analyzer and module for one transcription, or returns nil when none
    /// was ready (the caller builds a cold one as before). Throws only after a prepared one
    /// was actually used and failed, matching the cold path.
    func transcribePrepared(
        for language: SpeechLanguage,
        url: URL,
        hints: [String]
    ) async throws -> String? {
        guard let entry = takePrepared(for: language) else { return nil }
        do {
            let file = try AVAudioFile(forReading: url)
            await AppleSpeechContext.apply(hints, to: entry.analyzer)
            try await entry.analyzer.start(inputAudioFile: file, finishAfterFile: true)
            KeyboardProbeLog.shared.write("analyzer started (prepared) \(KeyboardProbeLog.memory())")
            return try await entry.module.finalText(of: url)
        } catch {
            await entry.analyzer.cancelAndFinishNow()
            throw error
        }
    }

    /// Drops everything prepared or still preparing: a cancelled dictation, a memory warning,
    /// another engine, or the keyboard going away.
    func cancel() {
        reset()
    }

    private func takePrepared(for language: SpeechLanguage) -> Prepared? {
        expiryTask?.cancel()
        expiryTask = nil
        if warmTask != nil {
            warmTask?.cancel()
            warmTask = nil
            generation += 1
        }
        guard let entry = prepared else { return nil }
        prepared = nil
        guard entry.language == language, Date().timeIntervalSince(entry.createdAt) < Self.lifetime else {
            Task { await entry.analyzer.cancelAndFinishNow() }
            return nil
        }
        return entry
    }

    private func expire(token: Int) async {
        guard token == generation, prepared != nil else { return }
        reset()
    }

    private func reset() {
        generation += 1
        warmTask?.cancel()
        warmTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        guard let entry = prepared else { return }
        prepared = nil
        Task { await entry.analyzer.cancelAndFinishNow() }
    }

    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
    }
}

@available(iOS 26.0, *)
enum KeyboardSpeech {
    enum Failure: HexDescribedError, NoSpeechError {
        case noLocale
        case empty

        var errorDescription: String? {
            switch self {
            case .noLocale: String(localized: "Apple's speech recognition can't dictate this language on this iPhone.")
            case .empty: String(localized: "No speech heard.")
            }
        }

        var meansNoSpeech: Bool {
            if case .empty = self { return true }
            return false
        }
    }

    /// Free memory the extension keeps before preparing an analyzer for the release. Apple's
    /// model runs in the speech service; the analyzer in the extension adds only a few MB.
    static let warmupHeadroomNeeded = 32 * 1_048_576

    /// Called when a keyboard capture starts: resolves the language and installed model in the
    /// background (filling the process cache), then, with room, builds and prepares the
    /// analyzer the release will use. It never downloads and never touches the audio session;
    /// any failure simply leaves the release to build cold as before.
    static func prewarm() {
        Task.detached(priority: .utility) {
            let settings = LanguageSettings()
            let preferred = Locale.preferredLanguages
            let current = Locale.current.identifier
            let started = Date()
            let token = await KeyboardSpeechWarmup.shared.beginPrewarm()
            guard let picked = await AppleSpeechLanguages.resolve(
                settings: settings, preferred: preferred, current: current
            ) else { return }
            let status = await AppleSpeechAssets.status(
                for: picked, settings: settings, preferred: preferred, current: current
            )
            guard status == .installed else {
                KeyboardProbeLog.shared.write("speech warmup: \(picked.identifier) \(picked.module.rawValue) not installed")
                return
            }
            if TwoLanguageDictationSettings().isEnabled { return }
            let available = os_proc_available_memory()
            guard KeyboardLaunchWork.hasRoom(headroom: available, needed: warmupHeadroomNeeded) else {
                KeyboardProbeLog.shared.write(
                    "speech warmup: language \(picked.identifier) ready, analyzer skipped, short of memory \(KeyboardProbeLog.memory())"
                )
                return
            }
            await KeyboardSpeechWarmup.shared.warm(
                language: picked, token: token, log: { KeyboardProbeLog.shared.write($0) }
            )
            KeyboardProbeLog.shared.write("speech warmup: language \(picked.identifier) ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        }
    }

    /// Forget a prepared analyzer when the dictation ends without Apple Speech or is cancelled.
    static func cancelWarmup() {
        Task { await KeyboardSpeechWarmup.shared.cancel() }
    }

    /// The transcript and the language it was transcribed in.
    static func transcribe(_ url: URL, hints: [String]) async throws -> (String, SpeechLanguage) {
        let log = KeyboardProbeLog.shared
        // The same rule as the app's (Settings › Dictation language, else Automatic), so the
        // keyboard uses the assets Hex downloaded.
        let settings = LanguageSettings()
        guard let picked = await AppleSpeechLanguages.resolve(settings: settings) else {
            // Only Speech listing languages, none of them the iPhone's, means it lacks yours.
            guard await AppleSpeechLanguages.listsNone() else { throw Failure.noLocale }
            log.write("speech lists no languages in the keyboard: handing over to Tell")
            throw SpeechModelNeedsHex.handOff(settings.effectiveDictationLanguage ?? "de-DE", settings: settings)
        }
        let speechHints = AppleSpeechContext.sanitized(hints)
        log.write("speech locale=\(picked.identifier) module=\(picked.module.rawValue) available=\(SpeechTranscriber.isAvailable)")
        // The model the app uses, else the same language on `DictationTranscriber`. One the
        // keyboard can't get (released since Hex downloaded it, or a download that failed here)
        // is Hex's to download: the Hex key says so until it installs.
        let started = Date()
        let language: SpeechLanguage
        do {
            // The keyboard's failures set nothing aside for Hex (`setsAside`): they are often
            // the keyboard's own reservation, not the language.
            language = try await AppleSpeechAssets.install(picked, settings: settings, setsAside: false, log: { log.write($0) })
        } catch {
            cancelWarmup()
            throw SpeechModelNeedsHex.keyboardError(for: error, language: picked.identifier, settings: settings)
        }
        if language != picked || Date().timeIntervalSince(started) > 0.5 {
            log.write("speech assets ready (\(language.module.rawValue) \(language.identifier)) after \(String(format: "%.1f", Date().timeIntervalSince(started))) s \(KeyboardProbeLog.memory())")
        }

        // Labs › Two-language dictation: the same recording read by a second installed
        // language too, merged word by word; the pipeline still runs as the primary language.
        let twoLanguage = TwoLanguageDictationSettings()
        if twoLanguage.isEnabled,
           let pair = await AppleSpeechTwoLanguage.usablePair(for: language),
           let merged = await AppleSpeechTwoLanguage.transcribe(
               url,
               pair: pair,
               vocabulary: speechHints,
               lingeringModels: false
           ) {
            cancelWarmup()
            try Task.checkCancellation()
            guard !merged.text.isEmpty else { throw await SpeechCheck.emptyError(Failure.empty, for: url) }
            log.write("two-language \(pair.secondary.identifier(.bcp47)) won=\(merged.winner.rawValue) \(KeyboardProbeLog.memory())")
            return (merged.text, language)
        }

        let text: String
        do {
            if let prepared = try await KeyboardSpeechWarmup.shared.transcribePrepared(
                for: language, url: url, hints: speechHints
            ) {
                text = prepared
            } else {
                let speech = AppleSpeechModule(language)
                let analyzer = SpeechAnalyzer(
                    modules: [speech.module],
                    options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
                )
                let file = try AVAudioFile(forReading: url)
                // Custom vocabulary, Learn how I type's meant words and the field context,
                // best effort, as the app does.
                await AppleSpeechContext.apply(speechHints, to: analyzer)
                do {
                    try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
                    log.write("analyzer started \(KeyboardProbeLog.memory())")
                    text = try await speech.finalText(of: url)
                } catch {
                    // A failed or cancelled transcription holds no analyzer.
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }
        } catch {
            // Our cached "installed" may be stale after a release: ask Apple again next time.
            await AppleSpeechAssets.invalidateInstalled(language, settings: settings)
            throw error
        }
        try Task.checkCancellation()
        guard !text.isEmpty else { throw await SpeechCheck.emptyError(Failure.empty, for: url) }
        return (text, language)
    }
}
