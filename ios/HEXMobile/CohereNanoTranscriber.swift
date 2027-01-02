import TellShared
import Foundation
import os

/// Cohere Transcribe 2.0 Nano (`CohereNanoModel`) through FluidAudio's `CoherePipeline`, in
/// Tell's own process on the Neural Engine. Never in the keyboard extension: this file belongs to
/// the app target only.
///
/// No dictation is lost to it: whatever goes wrong (files missing, no memory, a failed load or
/// decode, an empty or cut-off transcript) the recording goes to the engines Tell would use
/// without it (`fallbacks`, Parakeet first), and only if all of those fail too does it throw,
/// which keeps the recording for recovery. Only text in a script none of the chosen languages uses
/// goes nowhere (`SpeechCheck.ForeignScript`): another engine would guess at the same noise.
actor CohereNanoTranscriber: LocalTranscribing {
    enum TranscriberError: HexDescribedError {
        /// Not on the iPhone yet: `CohereNanoDownload` gets it beside the usual engine.
        case notDownloaded
        case notEnoughMemory
        case emptyTranscript
        /// A window ran out of the decoder's token budget: the text would be missing its tail.
        case truncated

        var errorDescription: String? {
            switch self {
            case .notDownloaded:
                String(localized: "The offline model isn't downloaded yet.")
            case .notEnoughMemory:
                String(localized: "Not enough memory for the offline model.")
            case .emptyTranscript:
                String(localized: "No speech heard.")
            case .truncated:
                String(localized: "The offline model couldn't transcribe everything you said. Your recording is kept.")
            }
        }
    }

    /// `ParakeetLoadGuard`'s and `ParakeetCompileRecord`'s keys.
    static let loadGuardModel = "cohereNano"
    static let compileRecordKey = "cohereNano.compiledForSystem"
    /// After a load that ended Tell, beside Try again.
    nonisolated static var setAsideMessage: String {
        String(localized: "Tell closed while getting the offline model ready, likely short of memory.")
    }

    /// Room to ask for before loading: about 200 MB resident on the Neural Engine, and Core ML
    /// needs more than that while it compiles for the first time.
    nonisolated static let loadMemory: UInt64 = 600 << 20

    /// On a real iPhone `0` means at or over the Jetsam limit (the simulator reports no limit).
    nonisolated static func hasRoomToLoad(
        available: UInt64,
        allowUnboundedZero: Bool = KeyboardParakeetBudget.defaultAllowUnboundedZero
    ) -> Bool {
        if available == 0 { return allowUnboundedZero }
        return available >= loadMemory
    }

    /// Whether Core ML compiled it for this iOS already, so loading it takes seconds.
    nonisolated static var isCompiled: Bool {
        ParakeetCompileRecord(key: compileRecordKey).isCurrent
    }

    nonisolated let engine: DictationEngine = .cohereNano
    let languageIdentifier: String

    private let directory: URL
    private let settings: CohereNanoSettings
    /// The engines to try instead, best first, made only when one is needed.
    private let fallbacks: @Sendable () async -> [any LocalTranscribing]
    private var pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private var loading: Task<CoherePipeline.LoadedModels, Error>?
    /// Bumped by `unload`, so a load that was under way doesn't keep its models.
    private var unloads = 0

    init(
        language: String,
        directory: URL = CohereNanoModel.directory,
        settings: CohereNanoSettings = CohereNanoSettings(),
        fallbacks: @escaping @Sendable () async -> [any LocalTranscribing]
    ) {
        languageIdentifier = language
        self.directory = directory
        self.settings = settings
        self.fallbacks = fallbacks
    }

    var languageName: String {
        SpeechLanguagePicker.displayName(for: languageIdentifier)
    }

    var isLoaded: Bool { models != nil }

    func prepare(
        progressHandler: @escaping @Sendable (ModelPreparationProgress) -> Void
    ) async throws {
        guard models == nil else { return }
        let compiled = Self.isCompiled
        progressHandler(ModelPreparationProgress(
            fractionCompleted: 0.1,
            detail: String(localized: "Getting the offline model ready"),
            isLongRunning: !compiled
        ))
        _ = try await loadedModels()
        progressHandler(ModelPreparationProgress(fractionCompleted: 1, detail: String(localized: "Getting the offline model ready")))
    }

    /// Loads again what `unload` freed, so it's there when the recording ends.
    func prewarm() async {
        _ = try? await loadedModels()
    }

    /// Frees the Core ML models. The next `prewarm` or `transcribe` loads them again.
    func unload() async {
        unloads &+= 1
        loading = nil
        models = nil
    }

    func transcribe(_ audioURL: URL) async throws -> String {
        try await transcribe(audioURL, vocabulary: [])
    }

    /// `vocabulary` only reaches a fallback: Cohere takes no recognition hints (the steps after
    /// recognition still spell the custom words).
    func transcribe(_ audioURL: URL, vocabulary: [String]) async throws -> String {
        let failure: Error
        do {
            let text = await SpeechCheck.heard(try await recognize(audioURL), in: audioURL)
            if !text.isEmpty { return try SpeechCheck.understood(text, languages: settings.languages) }
            failure = TranscriberError.emptyTranscript
        } catch is CancellationError {
            throw CancellationError()
        } catch let foreign as SpeechCheck.ForeignScript {
            throw foreign
        } catch {
            failure = error
        }
        try Task.checkCancellation()
        // Nothing in it: a fallback would only guess at the same noise.
        if case TranscriberError.emptyTranscript = failure, await SpeechCheck.isSilent(audioURL) { throw failure }
        KeyboardProbeLog.shared.write("cohere: falling back after \(failure) \(KeyboardProbeLog.memory())")

        var lastError = failure
        for fallback in await fallbacks() {
            do {
                try await fallback.prepare { _ in }
                // Apple Speech doesn't check the script itself.
                let text = try await fallback.transcribe(audioURL, vocabulary: vocabulary)
                return try SpeechCheck.understood(text, languages: settings.languages)
            } catch is CancellationError {
                throw CancellationError()
            } catch let foreign as SpeechCheck.ForeignScript {
                throw foreign
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func recognize(_ audioURL: URL) async throws -> String {
        let models = try await loadedModels()
        let samples = try AudioConverter().resampleAudioFile(audioURL)
        let first = try await recognize(samples, models)
        let budget = PauseRerun.budget(audioSeconds: Double(samples.count) / 16_000)
        let whole = try await PauseRerun.complete(first, samples: samples, languages: settings.languages, budget: budget) { piece in
            try await self.recognize(piece, models)
        }
        if whole.timedOut {
            // It may still be computing: the next dictation gets its own pipeline and models.
            pipeline = CoherePipeline()
            await unload()
        }
        return whole.text
    }

    private func recognize(_ samples: [Float], _ models: CoherePipeline.LoadedModels) async throws -> String {
        let result = try await pipeline.transcribeLong(
            audio: samples,
            models: models,
            language: settings.language?.fluidAudio,
            transcriptMode: settings.transcriptMode.fluidAudio,
            chunking: .pauseAligned(maxSeconds: 20, searchSeconds: 10),
            skipSilentWindows: true
        )
        guard result.cappedWindows == 0 else { throw TranscriberError.truncated }
        return CohereTranscriptText.unwrapped(result.text)
    }

    private func loadedModels() async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        if let loading { return try await loading.value }
        guard CohereNanoModel.hasCachedModel(in: directory) else { throw TranscriberError.notDownloaded }
        guard Self.hasRoomToLoad(available: UInt64(max(0, os_proc_available_memory()))) else {
            throw TranscriberError.notEnoughMemory
        }

        let directory = directory
        let task = Task {
            let decoder = directory.appendingPathComponent(CohereNanoModel.decoderFolder, isDirectory: true)
            return try await CoherePipeline.loadModels(
                encoderDir: directory.appendingPathComponent(CohereNanoModel.encoderFolder, isDirectory: true),
                decoderDir: decoder,
                vocabDir: decoder,
                model: .transcribe2Nano,
                decoderVariant: .v3,
                computeUnits: .cpuAndNeuralEngine
            )
        }
        loading = task
        let generation = unloads
        // Only the load, where iOS can end Tell short of memory, counts for the guard.
        let loads = ParakeetLoadGuard(model: Self.loadGuardModel)
        loads.begin()
        do {
            let loaded = try await task.value
            loads.end(loaded: true)
            // Deleted during the load: the next download compiles again.
            if CohereNanoModel.hasCachedModel() {
                ParakeetCompileRecord(key: Self.compileRecordKey).markCurrent()
            }
            if generation == unloads {
                models = loaded
                loading = nil
            }
            return loaded
        } catch {
            loads.end(loaded: false)
            if generation == unloads { loading = nil }
            throw error
        }
    }
}

extension CohereNanoTranscriber.TranscriberError: NoSpeechError {
    var meansNoSpeech: Bool { self == .emptyTranscript }
}
