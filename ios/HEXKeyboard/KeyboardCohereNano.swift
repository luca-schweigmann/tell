import Darwin
import TellShared
import Foundation
import NaturalLanguage

#if TELL_KEYBOARD_TESTS
@testable import Tell
#endif

/// Main-actor ownership of a single model, including loads and transcriptions in flight.
/// A memory warning drops the models as soon as their current use finishes.
@MainActor
final class KeyboardCohereSession<Model: Sendable> {
    private(set) var model: Model?
    private(set) var loading = false
    private(set) var transcribing = false
    private var releasePending = false
    private var warnedAt: Date?
    private var failedReset: String?
    static var cooldown: TimeInterval { 300 }

    var occupiesSlot: Bool { model != nil || loading || transcribing }

    /// Loaded and free to transcribe now: not loading, not already busy, not being released.
    var isReadyForTranscription: Bool {
        model != nil && !loading && !transcribing && !releasePending
    }

    func mayAttempt(physicalMemory: UInt64, enabled: Bool, reset: String, now: Date = Date()) -> Bool {
        physicalMemory >= 7_000_000_000 && enabled && failedReset != reset
            && warnedAt.map { now.timeIntervalSince($0) >= Self.cooldown } != false
    }

    func wantsTakeover(physicalMemory: UInt64, enabled: Bool, cached: Bool,
                       interrupted: Bool, reset: String, now: Date = Date()) -> Bool {
        cached && !interrupted && mayAttempt(physicalMemory: physicalMemory, enabled: enabled, reset: reset, now: now)
    }

    /// The previous engine must relinquish its slot before we start an async load.
    func loadIfExclusive(
        relinquishParakeet: () -> Bool,
        guard loadGuard: KeyboardCohereLoadGuard,
        reset: String,
        load: () async throws -> Model
    ) async {
        guard !occupiesSlot, !loadGuard.lastLoadWasInterrupted, relinquishParakeet() else { return }
        loading = true
        defer { loading = false; releasePending = false }
        do {
            try loadGuard.begin()
            defer { loadGuard.end() }
            let loaded = try await load()
            if !releasePending { model = loaded }
        } catch {
            failedReset = reset
            KeyboardProbeLog.shared.write("cohere keyboard: load failed: \(error)")
        }
    }

    func withModel<T>(
        guard loadGuard: KeyboardCohereLoadGuard? = nil,
        _ operation: (Model) async throws -> T
    ) async rethrows -> T? {
        guard let model, !releasePending, !transcribing else { return nil }
        if let loadGuard {
            guard !loadGuard.lastLoadWasInterrupted else { return nil }
            do {
                try loadGuard.begin()
            } catch {
                KeyboardProbeLog.shared.write("cohere keyboard: crash guard couldn't be written: \(error)")
                return nil
            }
        }
        transcribing = true
        defer {
            loadGuard?.end()
            transcribing = false
            if releasePending { self.model = nil; releasePending = false }
        }
        return try await operation(model)
    }

    @discardableResult
    func relinquish() -> Bool {
        if loading || transcribing {
            releasePending = true
            return false
        }
        model = nil
        return true
    }

    func memoryWarning(now: Date = Date()) {
        warnedAt = now
        relinquish()
    }

    func markFailed(reset: String) {
        failedReset = reset
        relinquish()
    }
}

/// Only precompiled, complete model bundles from the App Group. No network path.
@MainActor
final class KeyboardCohereNano {
    static let shared = KeyboardCohereNano()

    struct Transcript {
        let text: String
        let language: SpeechLanguage
        let engine = "Cohere Transcribe 2.0 Nano (keyboard)"
    }

    private let session = KeyboardCohereSession<CoherePipeline.LoadedModels>()
    private let settings = CohereNanoSettings()

    private var checkingCache = false
    private var checkedLaunch = false
    /// The App Group's Cohere bundle was actually found complete on disk by `warmUp`.
    private var cacheVerified = false

    private init() {}

    // Resolve the App Group and inspect all eleven files once per attempt, off
    // the keyboard's drawing thread. Never use the app-local fallback directory.
    private nonisolated static func cachedDirectory() async -> URL? {
        await Task.detached(priority: .utility) { () -> URL? in
            guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: KeyboardBridge.appGroup)
            else { return nil }
            let directory = SpeechModelStore.groupRoot(in: group)
                .appendingPathComponent(CohereNanoCache.folderName, isDirectory: true)
            let encoder = directory.appendingPathComponent(CohereNanoCache.encoderFolder, isDirectory: true)
            let decoder = directory.appendingPathComponent(CohereNanoCache.decoderFolder, isDirectory: true)
            guard CohereNanoCache.hasCachedModel(in: directory),
                  CoreMLCompileGuard.isCompiled(encoder.appendingPathComponent("cohere_encoder.mlmodelc")),
                  CoreMLCompileGuard.isCompiled(decoder.appendingPathComponent("cohere_decoder_cache_external_v3.mlmodelc"))
            else { return nil }
            return directory
        }.value
    }

    /// False lets Parakeet try instead. Recheck the budget and user choice after
    /// the asynchronous probe, before giving up an existing engine or loading.
    func warmUp(hasRoom: () -> Bool, relinquishParakeet: () -> Bool) async -> Bool {
        let reset = settings.keyboardReset
        let physicalMemory = ProcessInfo.processInfo.physicalMemory
        guard session.mayAttempt(physicalMemory: physicalMemory, enabled: settings.isEnabled, reset: reset) else {
            cacheVerified = false
            return false
        }
        if checkingCache || session.loading { return true }
        guard session.model != nil || hasRoom() else { return false }
        checkingCache = true
        defer { checkingCache = false }
        let loadGuard = KeyboardCohereLoadGuard(reset: reset)
        if !checkedLaunch {
            checkedLaunch = true
            loadGuard.noteLaunch()
        }
        let cached = await Self.cachedDirectory()
        guard settings.keyboardReset == reset,
              session.wantsTakeover(
                  physicalMemory: physicalMemory, enabled: settings.isEnabled,
                  cached: cached != nil, interrupted: loadGuard.lastLoadWasInterrupted, reset: reset
              ), let directory = cached else {
            cacheVerified = false
            return false
        }
        cacheVerified = true
        if session.model != nil { return true }
        guard hasRoom() else { return false }
        await session.loadIfExclusive(
            relinquishParakeet: relinquishParakeet,
            guard: loadGuard, reset: reset
        ) {
            let encoder = directory.appendingPathComponent(CohereNanoCache.encoderFolder, isDirectory: true)
            let decoder = directory.appendingPathComponent(CohereNanoCache.decoderFolder, isDirectory: true)
            return try await CoherePipeline.loadModels(
                encoderDir: encoder, decoderDir: decoder, vocabDir: decoder,
                model: .transcribe2Nano, decoderVariant: .v3, computeUnits: .cpuAndNeuralEngine
            )
        }
        // The other engine may still be unloading. Its cleanup will retry.
        return settings.keyboardReset == reset && session.mayAttempt(
            physicalMemory: physicalMemory, enabled: settings.isEnabled, reset: reset
        )
    }

    func relinquish() -> Bool { session.relinquish() }
    func handleMemoryWarning() { session.memoryWarning() }

    /// Whether the loaded model would take this dictation before Apple Speech, with the same
    /// availability guards its `transcribe` uses. Read before choosing the live single-pass path:
    /// an optional model that isn't actually ready must never discard Apple's live analyzer.
    func willTranscribe(audioSeconds: Double) -> Bool {
        guard settings.isEnabled, cacheVerified, session.isReadyForTranscription,
              audioSeconds <= KeyboardParakeetBudget.longestAudio else { return false }
        let available = os_proc_available_memory()
        return (available == 0 && KeyboardParakeetBudget.defaultAllowUnboundedZero)
            || available >= KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: audioSeconds)
    }

    /// nil hands the recording to the next engine. Throws only `SpeechCheck.ForeignScript`: not
    /// understood, so no other engine is asked and the recording stays; and `CancellationError`
    /// once its task is cancelled, which says nothing about the model.
    func transcribe(_ url: URL, audioSeconds: Double) async throws -> Transcript? {
        guard session.isReadyForTranscription, settings.isEnabled,
              audioSeconds <= KeyboardParakeetBudget.longestAudio else { return nil }
        guard await Self.cachedDirectory() != nil else {
            cacheVerified = false
            return nil
        }
        guard settings.isEnabled else { return nil }
        let available = os_proc_available_memory()
        guard (available == 0 && KeyboardParakeetBudget.defaultAllowUnboundedZero)
                || available >= KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: audioSeconds) else {
            return nil
        }
        let reset = settings.keyboardReset
        let runGuard = KeyboardCohereLoadGuard(reset: reset)
        let languages = settings.languages
        let language = settings.language
        let mode = settings.transcriptMode
        let started = Date()
        do {
            return try await session.withModel(guard: runGuard) { models in
                // Keyboard recordings are already 16 kHz mono: read them directly without
                // resampling. Older 48 kHz/44.1 kHz recordings still take the converter path.
                let samples: [Float]
                if let direct = try KeyboardAudioFile.read16kMono(url) {
                    samples = direct
                } else {
                    samples = try AudioConverter().resampleAudioFile(url)
                }
                let first = try await Self.recognize(samples, models: models, language: language, mode: mode)
                let budget = min(
                    PauseRerun.budget(audioSeconds: audioSeconds),
                    KeyboardJobWatchdog.secondPassLimit(elapsed: Date().timeIntervalSince(started))
                )
                let whole = try await PauseRerun.complete(first, samples: samples, languages: languages, budget: budget) {
                    try await Self.recognize($0, models: models, language: language, mode: mode)
                }
                // The models may still be busy with it: the next dictation loads them afresh.
                if whole.timedOut { session.relinquish() }
                let text = try SpeechCheck.understood(await SpeechCheck.heard(whole.text, in: url), languages: languages)
                // Nothing written is right for a recording with nothing in it, else a failure.
                if text.isEmpty, !(await SpeechCheck.isSilent(url)) { throw TranscriptionFailure.incomplete }
                let detected = language?.rawValue ?? NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
                return Transcript(text: text, language: SpeechLanguage(
                    locale: Locale(identifier: detected ?? Locale.current.identifier), module: .speech
                ))
            }
        } catch let foreign as SpeechCheck.ForeignScript {
            throw foreign
        } catch where Task.isCancelled {
            throw CancellationError()
        } catch {
            session.markFailed(reset: reset)
            KeyboardProbeLog.shared.write("cohere keyboard: transcription failed, using fallback: \(error)")
            return nil
        }
    }

    private nonisolated static func recognize(
        _ samples: [Float], models: CoherePipeline.LoadedModels, language: CohereLanguage?, mode: CohereTranscriptMode
    ) async throws -> String {
        let result = try await CoherePipeline().transcribeLong(
            audio: samples, models: models, language: language?.fluidAudio,
            transcriptMode: mode.fluidAudio, chunking: .pauseAligned(maxSeconds: 20, searchSeconds: 10),
            skipSilentWindows: true
        )
        guard result.cappedWindows == 0 else { throw TranscriptionFailure.incomplete }
        return CohereTranscriptText.unwrapped(result.text)
    }

    private enum TranscriptionFailure: Error { case incomplete }
}
