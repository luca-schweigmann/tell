import CoreML
import Darwin
import TellShared
import Foundation

/// Settings › Dictation › Speech model in keyboard (on unless turned off): the keyboard's own dictation
/// transcribed with Parakeet on the Neural Engine, in the keyboard's process, so Hex needn't be
/// open or warm.
/// English uses Parakeet V2; a language Settings › Dictation › Model: Multilingual dictates uses Parakeet
/// Ultra. Both load from the App Group (`SpeechModelStore`), after the keyboard's first frame
/// and launch work (`warmUp`), and stay loaded while the keyboard's process lives, until a
/// memory warning. The first load compiles the model for the Neural Engine (17 s for V2, 12 s
/// for Ultra on an iPhone 17 Pro); dictation never waits for it. Whenever the experiment is off
/// or the model isn't loaded, on the Neural Engine and within the keyboard's memory
/// (`KeyboardParakeetBudget`), `KeyboardTranscription` uses Apple's speech recognition,
/// exactly as with the experiment off.
@MainActor
final class KeyboardParakeet {
    static let shared = KeyboardParakeet()

    struct Choice: Equatable {
        let multilingual: Bool
        /// BCP 47: the language the text goes through Hex's steps in.
        let language: String

        var directory: URL { multilingual ? SpeechModelStore.parakeetUltra : SpeechModelStore.parakeetV2 }
        var engineName: String { multilingual ? "Parakeet Ultra (keyboard)" : "Parakeet V2 (keyboard)" }
        var label: String { multilingual ? "parakeet-ultra" : "parakeet-v2" }
    }

    struct Transcript {
        let text: String
        let language: SpeechLanguage
        let engine: String
    }

    private struct Loaded {
        let multilingual: Bool
        let manager: AsrManager
        let seconds: Double
        let cold: Bool
        let at: Date
    }

    private var loaded: Loaded?
    private var loadTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    /// Models that didn't load or didn't run on the Neural Engine in this process.
    private var setAside: Set<Bool> = []
    private var memoryWarnedAt: Date?
    private var isTranscribing = false
    private var releasesAfterTranscription = false
    private var lastNote = ""
    private var checkedLoadGuardLaunch = false

    /// A load past this is logged; it goes on, and Hex's row stops saying it's getting ready.
    static let loadPatience: TimeInterval = 180
    /// Evidence the model is on the Neural Engine: the keyboard's Neural Engine memory, which
    /// rose 468 MB (V2) and 607 MB (Ultra) on the iPhone 17 Pro.
    static let neuralEngineEvidence = 100 * KeyboardParakeetBudget.megabyte
    /// After a memory warning, no new load in this process for this long.
    static let reloadAfterWarning: TimeInterval = 300
    /// A load this long compiled the model: on an iPhone 17 Pro a load Core ML had compiled
    /// before took 0.3 s, one that compiled 11.6 s (Ultra) to 16.5 s (V2).
    static let compilingLoad: TimeInterval = 5

    /// The model the keyboard would transcribe with, or nil for Apple's speech recognition,
    /// resolved from the shared `KeyboardParakeetPlan`.
    nonisolated static func choice() -> Choice? {
        guard let picked = KeyboardParakeetPlan.current().modelChoice else { return nil }
        return Choice(multilingual: picked.model.isMultilingual, language: picked.language)
    }

    /// After the keyboard's first frame and launch work: notes the keyboard's memory limit for
    /// Hex's download, then loads the model it would use, off the main thread, when it fits.
    /// `memoryWarned`: iOS warned the keyboard's view controller about memory since it opened.
    func warmUp(memoryWarned: Bool = false) {
        let measured = Self.memory()
        if measured.available > 0 {
            KeyboardParakeetSettings().recordKeyboardLimit(measured.footprint + measured.available)
        }
        // No model for this keyboard (`KeyboardParakeetPlan`): Hex reads the same plan and says
        // why itself (a limit under 131 MB, another language, nothing downloaded).
        guard let choice = Self.choice() else { return }
        let settings = KeyboardParakeetSettings()
        if loaded?.multilingual == choice.multilingual {
            // Still loaded: say so again if Hex cleared it (the switch turned off and on).
            if settings.keyboardState?.state != .ready {
                settings.setKeyboardState(.ready, multilingual: choice.multilingual)
            }
            return
        }
        // Try again in Hex, or a model Hex removed: what didn't load in this process may load now.
        let guards = KeyboardParakeetLoadGuard.all(reset: settings.keyboardReset)
        if !checkedLoadGuardLaunch {
            checkedLoadGuardLaunch = true
            guards.forEach { $0.noteLaunch() }
        }
        if settings.purgesCompiled {
            setAside.removeAll()
            guards.forEach { $0.forget() }
        }
        // A load in flight said `.preparing`; one set aside said why when it was.
        guard loadTask == nil, cleanupTask == nil, !setAside.contains(choice.multilingual) else { return }
        if let lock = guards.first(where: { $0.multilingual == choice.multilingual && $0.isLocked }) {
            note("parakeet: \(choice.label) locked, \(lock.interruptions) in a row ended the keyboard (\(lock.work.rawValue))")
            setAside.insert(choice.multilingual)
            settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .loadFailed)
            return
        }
        // iOS warned this keyboard about memory (this view controller, or within
        // `reloadAfterWarning`): no load, and the page says so rather than what an older
        // keyboard last said.
        if memoryWarned || memoryWarnedAt.map({ Date().timeIntervalSince($0) < Self.reloadAfterWarning }) == true {
            note("parakeet: \(choice.label) not loaded after a memory warning")
            settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .shortOfMemory)
            return
        }
        let memory = Self.memory()
        guard KeyboardParakeetBudget.allowsLoad(footprint: memory.footprint, available: memory.available) else {
            note("parakeet: \(choice.label) not loaded, short of memory \(memory)")
            // What was free goes with it, for Settings' line; it stays on the iPhone.
            settings.setKeyboardState(
                .unavailable, multilingual: choice.multilingual, reason: .shortOfMemory, free: memory.available
            )
            return
        }
        guard Self.hasNeuralEngine else {
            note("parakeet: no Neural Engine here")
            setAside.insert(choice.multilingual)
            settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .noNeuralEngine)
            return
        }
        if loaded != nil {
            guard !isTranscribing else { return }
            release(reason: "language changed")
            return
        }
        // Hex removed the model the person switched away from: its compiled copy goes too.
        if settings.purgesCompiled {
            settings.purgesCompiled = false
            Self.purgeCompiledModels()
        }
        let loadGuard = KeyboardParakeetLoadGuard(multilingual: choice.multilingual, work: .load, reset: settings.keyboardReset)
        do {
            try loadGuard.begin()
        } catch {
            note("parakeet: \(choice.label) not loaded, the crash guard couldn't be written: \(error)")
            setAside.insert(choice.multilingual)
            settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .loadFailed)
            return
        }
        settings.setKeyboardState(.preparing, multilingual: choice.multilingual)
        KeyboardProbeLog.shared.write("parakeet: loading \(choice.label) \(memory)")
        let started = Date()
        loadTask = Task { [weak self] in
            var succeeded = false
            defer { loadGuard.end(succeeded: succeeded) }
            let neuralBefore = Self.memory().neural
            do {
                let manager = try await Self.load(choice)
                let after = Self.memory()
                let onEngine: Bool
                if after.neural - neuralBefore >= Self.neuralEngineEvidence {
                    onEngine = true
                } else {
                    // Before iOS 27 the Neural Engine's memory isn't the process's: ask Core ML,
                    // unless a memory warning already cancelled this load.
                    onEngine = after.neural == 0 && !Task.isCancelled ? await Self.plansNeuralEngine(choice) : false
                }
                guard let self else { return }
                if Task.isCancelled {
                    await manager.cleanup()
                    self.loadStoppedByMemoryWarning(choice)
                    return
                }
                defer {
                    self.loadTask = nil
                    if CohereNanoSettings().isEnabled { KeyboardTranscription.warmUp() }
                }
                let seconds = Date().timeIntervalSince(started)
                guard onEngine else {
                    await manager.cleanup()
                    self.setAside.insert(choice.multilingual)
                    settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .notOnNeuralEngine)
                    KeyboardProbeLog.shared.write("parakeet: \(choice.label) not on the Neural Engine, Apple's speech recognition \(Self.memory())")
                    return
                }
                let cold = seconds >= Self.compilingLoad
                self.loaded = Loaded(multilingual: choice.multilingual, manager: manager, seconds: seconds, cold: cold, at: Date())
                succeeded = true
                settings.setKeyboardState(.ready, multilingual: choice.multilingual)
                settings.setLoadedOnce(true, multilingual: choice.multilingual)
                KeyboardProbeLog.shared.write(
                    "parakeet: \(choice.label) loaded in \(String(format: "%.1f", seconds)) s (\(cold ? "cold" : "warm")) \(after)"
                )
            } catch {
                guard let self else { return }
                if Task.isCancelled { return self.loadStoppedByMemoryWarning(choice) }
                self.loadTask = nil
                self.setAside.insert(choice.multilingual)
                settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .loadFailed)
                KeyboardProbeLog.shared.write("parakeet: \(choice.label) didn't load: \(error) \(Self.memory())")
            }
        }
        // A load still going isn't one the keyboard can't use, so it's only logged. It used to
        // say `.unavailable`: a keyboard suspended mid-load that came back after 3 minutes said
        // so seconds before the load finished.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.loadPatience))
            guard let self, self.loadTask != nil, self.loaded == nil else { return }
            KeyboardProbeLog.shared.write("parakeet: \(choice.label) still loading after \(Int(Self.loadPatience)) s")
        }
    }

    /// A load `handleMemoryWarning` cancelled has let go of its models. `loadTask` stays set until
    /// here, so neither Cohere nor another load starts beside one still unwinding.
    private func loadStoppedByMemoryWarning(_ choice: Choice) {
        loadTask = nil
        let settings = KeyboardParakeetSettings()
        if settings.isEnabled {
            settings.setKeyboardState(.unavailable, multilingual: choice.multilingual, reason: .shortOfMemory)
        } else {
            settings.setKeyboardState(nil)
        }
        KeyboardProbeLog.shared.write("parakeet: \(choice.label) load stopped after a memory warning \(Self.memory())")
        if CohereNanoSettings().isEnabled { KeyboardTranscription.warmUp() }
    }

    /// Whether the loaded model would take this dictation before Apple Speech, with the same
    /// guards its `transcribe` uses. Read before choosing the live single-pass path.
    func willTranscribe(audioSeconds: Double) -> Bool {
        guard let choice = Self.choice(), let loaded, loaded.multilingual == choice.multilingual,
              !isTranscribing, audioSeconds <= KeyboardParakeetBudget.longestAudio else { return false }
        let memory = Self.memory()
        return KeyboardParakeetBudget.allowsTranscription(
            footprint: memory.footprint, available: memory.available, audioSeconds: audioSeconds
        )
    }

    /// Transcribes `url` with the loaded model, or returns nil for Apple's speech recognition
    /// (with the reason in the probe log): the experiment off, the model not loaded yet, another
    /// transcription running, a recording longer than `KeyboardParakeetBudget.longestAudio` or
    /// without the room it needs, nothing heard in a recording that isn't silent, or an error.
    /// Empty text: nothing was said, and Apple's speech recognition needn't try. Throws only
    /// `SpeechCheck.ForeignScript`: not understood, so Apple isn't asked and the recording stays;
    /// and `CancellationError` once its task is cancelled.
    func transcribe(_ url: URL, audioSeconds: Double) async throws -> Transcript? {
        guard let choice = Self.choice() else { return nil }
        let before = Self.memory()
        func fallback(_ reason: String) -> Transcript? {
            KeyboardProbeLog.shared.write("parakeet: dictation engine=apple (\(reason)) audio=\(String(format: "%.1f", audioSeconds)) s \(before)")
            return nil
        }
        guard let loaded, loaded.multilingual == choice.multilingual else {
            return fallback(loadTask != nil ? "\(choice.label) still loading" : "\(choice.label) not loaded")
        }
        guard !isTranscribing else { return fallback("another transcription running") }
        // FluidAudio holds the whole recording in memory; Apple's speech recognition streams it.
        guard audioSeconds <= KeyboardParakeetBudget.longestAudio else {
            return fallback("longer than \(Int(KeyboardParakeetBudget.longestAudio)) s")
        }
        guard KeyboardParakeetBudget.allowsTranscription(
            footprint: before.footprint, available: before.available, audioSeconds: audioSeconds
        ) else {
            return fallback("short of memory for \(String(format: "%.0f", audioSeconds)) s of audio")
        }
        let runGuard = KeyboardParakeetLoadGuard(multilingual: choice.multilingual, work: .transcription)
        do {
            try runGuard.begin()
        } catch {
            return fallback("the crash guard couldn't be written: \(error)")
        }
        isTranscribing = true
        var hung = false
        var succeeded = false
        defer {
            runGuard.end(succeeded: succeeded)
            isTranscribing = false
            if releasesAfterTranscription {
                releasesAfterTranscription = false
                release(reason: "memory warning")
            } else if hung {
                release(reason: "second pass timed out")
            }
        }
        let sampler = FootprintPeak()
        sampler.start()
        let started = Date()
        do {
            let manager = loaded.manager
            let layers = await manager.decoderLayerCount
            var state = TdtDecoderState.make(decoderLayers: layers)
            let result: ASRResult
            let streamingThreshold = Double(ASRConfig.default.streamingThreshold) / Double(ASRConfig.default.sampleRate)
            if audioSeconds > streamingThreshold {
                // Longer recordings use FluidAudio's disk-backed path; a 16 kHz PCM WAV is
                // mapped in place there without resampling or copying the whole file.
                result = try await manager.transcribe(url, decoderState: &state)
            } else {
                // Keyboard WAVs are already 16 kHz mono: read them directly without a
                // resampling pass. Older 48 kHz/44.1 kHz recordings still take the converter.
                let samples: [Float]
                if let direct = try KeyboardAudioFile.read16kMono(url) {
                    samples = direct
                } else {
                    samples = try AudioConverter().resampleAudioFile(url)
                }
                result = try await manager.transcribe(samples, decoderState: &state)
            }
            let completed = try await SpeechCheck.completed(
                result.text, by: manager, from: url,
                limit: KeyboardJobWatchdog.secondPassLimit(elapsed: Date().timeIntervalSince(started))
            )
            hung = completed.timedOut
            succeeded = !hung
            let whole = completed.text
            let seconds = Date().timeIntervalSince(started)
            let peak = sampler.stop()
            let text = try SpeechCheck.understood(await SpeechCheck.heard(whole.trimmingCharacters(in: .whitespacesAndNewlines), in: url))
            if text.isEmpty, !(await SpeechCheck.isSilent(url)) { return fallback("\(choice.label) heard nothing") }
            KeyboardProbeLog.shared.write(String(
                format: "parakeet: dictation engine=%@ limit=%.0f MB footprint before=%.1f MB peak=%.1f MB load=%.1f s (%@, %.0f s ago) transcribe=%.2f s audio=%.1f s neural=%.0f MB",
                choice.label, Self.mb(before.footprint + before.available), Self.mb(before.footprint), Self.mb(peak),
                loaded.seconds, loaded.cold ? "cold" : "warm", Date().timeIntervalSince(loaded.at), seconds, audioSeconds,
                Self.mb(Self.memory().neural)
            ))
            return Transcript(
                text: text,
                language: SpeechLanguage(locale: Locale(identifier: choice.language), module: .speech),
                engine: choice.engineName
            )
        } catch let foreign as SpeechCheck.ForeignScript {
            throw foreign
        } catch where Task.isCancelled {
            _ = sampler.stop()
            throw CancellationError()
        } catch {
            _ = sampler.stop()
            return fallback("\(choice.label) failed: \(error)")
        }
    }

    /// iOS warned the keyboard about memory: the model goes, now or once its transcription
    /// ends, a load in flight stops, and no new load starts in this process for `reloadAfterWarning`.
    func handleMemoryWarning() {
        memoryWarnedAt = Date()
        // `loadStoppedByMemoryWarning` runs once the load has let go of its models.
        loadTask?.cancel()
        guard loaded != nil else { return }
        if isTranscribing {
            releasesAfterTranscription = true
        } else {
            release(reason: "memory warning")
        }
    }

    /// Cohere can start only after any Parakeet load, transcription and cleanup has finished.
    func relinquishForCohere() -> Bool {
        guard loadTask == nil, cleanupTask == nil, !isTranscribing else { return false }
        if loaded != nil {
            release(reason: "Cohere takeover")
            return false
        }
        return true
    }

    private func release(reason: String) {
        guard let current = loaded else { return }
        loaded = nil
        cleanupTask = Task {
            await current.manager.cleanup()
            cleanupTask = nil
            if reason != "memory warning" { KeyboardTranscription.warmUp() }
        }
        if KeyboardParakeetSettings().isEnabled {
            KeyboardParakeetSettings().setKeyboardState(nil)
        }
        KeyboardProbeLog.shared.write("parakeet: released (\(reason)) \(Self.memory())")
    }

    private func note(_ message: String) {
        guard message != lastNote else { return }
        lastNote = message
        KeyboardProbeLog.shared.write(message)
    }

    /// Removes Core ML's compiled copies in the keyboard's Caches (`com.apple.e5rt.e5bundlecache`,
    /// 234 MB for English's model on an iPhone 17 Pro), once Hex removed the model the person
    /// switched away from (`KeyboardParakeetSettings.purgesCompiled`). Only before a load, with
    /// nothing loaded: the picked model compiles again (12 to 17 s, Apple's speech recognition
    /// meanwhile). The Neural Engine's own cache is iOS's (`com.apple.aned`), out of reach.
    nonisolated static func purgeCompiledModels() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var folders = [caches.appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)]
        if let bundle = Bundle.main.bundleIdentifier {
            folders.append(caches.appendingPathComponent(bundle, isDirectory: true)
                .appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true))
        }
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            let removed = (try? FileManager.default.removeItem(at: folder)) != nil
            KeyboardProbeLog.shared.write("parakeet: compiled copies \(removed ? "removed" : "not removed") at \(folder.lastPathComponent)")
        }
    }

    // MARK: - Loading

    /// The four models as the app loads Parakeet (the preprocessor on the CPU, the rest on the
    /// CPU and Neural Engine, never the GPU, which a keyboard may only use in the background
    /// role), off the main thread; one chunk at a time.
    nonisolated private static func load(_ choice: Choice) async throws -> AsrManager {
        let loading = Task.detached(priority: .utility) { try loadModels(choice) }
        let models = try await withTaskCancellationHandler {
            try await loading.value
        } onCancel: {
            loading.cancel()
        }
        try Task.checkCancellation()
        let manager = AsrManager(config: ASRConfig(parallelChunkConcurrency: 1))
        try await manager.loadModels(models)
        return manager
    }

    nonisolated private static func loadModels(_ choice: Choice) throws -> AsrModels {
        let directory = choice.directory
        func model(_ name: String, _ units: MLComputeUnits) throws -> MLModel {
            // Core ML can't stop within one model, so a cancelled load stops before the next.
            try Task.checkCancellation()
            let configuration = AsrModels.defaultConfiguration()
            configuration.computeUnits = units
            // Compiled bundles only: the keyboard never compiles a model (Hex #2924).
            return try CoreMLCompileGuard.loadCompiled(directory.appendingPathComponent(name), configuration: configuration)
        }
        let preprocessor = try model(ModelNames.ASR.preprocessorFile, .cpuOnly)
        let encoder = try model(ModelNames.ASR.encoderFile, .cpuAndNeuralEngine)
        let decoder = try model(ModelNames.ASR.decoderFile, .cpuAndNeuralEngine)
        let joint = try model(choice.multilingual ? ModelNames.ASR.jointV3File : ModelNames.ASR.jointFile, .cpuAndNeuralEngine)
        let data = try Data(contentsOf: directory.appendingPathComponent(ModelNames.ASR.vocabularyFile))
        var vocabulary: [Int: String] = [:]
        for (key, token) in (try JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:] {
            if let id = Int(key) { vocabulary[id] = token }
        }
        let configuration = AsrModels.defaultConfiguration()
        return AsrModels(
            encoder: encoder,
            preprocessor: preprocessor,
            decoder: decoder,
            joint: joint,
            configuration: configuration,
            vocabulary: vocabulary,
            version: choice.multilingual ? .ultra : .v2
        )
    }

    nonisolated private static var hasNeuralEngine: Bool {
        MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
    }

    /// Whether Core ML puts most of the encoder's work on the Neural Engine.
    nonisolated private static func plansNeuralEngine(_ choice: Choice) async -> Bool {
        let configuration = AsrModels.defaultConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(
            contentsOf: choice.directory.appendingPathComponent(ModelNames.ASR.encoderFile),
            configuration: configuration
        ), case .program(let program) = plan.modelStructure else { return false }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred { neural += weight }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return total > 0 && neural / total >= 0.5
    }

    // MARK: - Memory

    struct Memory: CustomStringConvertible {
        let footprint: Int
        let available: Int
        /// The Neural Engine's memory for this process, outside the footprint iOS limits.
        let neural: Int

        var description: String {
            String(
                format: "[limit %.0f MB, footprint %.1f MB, available %.1f MB, neural %.0f MB]",
                KeyboardParakeet.mb(footprint + available), KeyboardParakeet.mb(footprint),
                KeyboardParakeet.mb(available), KeyboardParakeet.mb(neural)
            )
        }
    }

    nonisolated static func memory() -> Memory {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return Memory(footprint: 0, available: os_proc_available_memory(), neural: 0) }
        return Memory(
            footprint: Int(info.phys_footprint),
            available: os_proc_available_memory(),
            neural: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
        )
    }

    nonisolated static func mb(_ bytes: Int) -> Double {
        Double(bytes) / Double(KeyboardParakeetBudget.megabyte)
    }
}

/// The highest footprint while a transcription runs, sampled every 20 ms.
private nonisolated final class FootprintPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0
    private var timer: DispatchSourceTimer?

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.record(KeyboardParakeet.memory().footprint)
        }
        timer.resume()
        self.timer = timer
    }

    private func record(_ footprint: Int) {
        lock.withLock { peak = max(peak, footprint) }
    }

    func stop() -> Int {
        timer?.cancel()
        timer = nil
        record(KeyboardParakeet.memory().footprint)
        return lock.withLock { peak }
    }
}

/// The keyboard's transcription: cached Cohere on eligible devices, otherwise Parakeet
/// where `KeyboardParakeet` can, else Apple's speech
/// recognition exactly as before (`KeyboardSpeech`). Returns the engine's name with the text.
@MainActor
enum KeyboardTranscription {
    static func warmUp(memoryWarned: Bool = false) {
        let cohere = KeyboardCohereNano.shared
        if memoryWarned { cohere.handleMemoryWarning() }
        Task {
            let selected = await cohere.warmUp(
                hasRoom: {
                    let memory = KeyboardParakeet.memory()
                    return KeyboardParakeetBudget.allowsLoad(footprint: memory.footprint, available: memory.available)
                },
                relinquishParakeet: KeyboardParakeet.shared.relinquishForCohere
            )
            if !selected, cohere.relinquish() {
                KeyboardParakeet.shared.warmUp(memoryWarned: memoryWarned)
            }
        }
    }

    /// Whether the single-pass live path must stand aside for this dictation
    /// (`LiveSinglePass.standAsideReason`). Nil on the default settings.
    static func liveSinglePassFailure(
        audioSeconds: Double,
        defaults: UserDefaults? = TellAppGroup.sharedGroupDefaults
    ) -> LiveSinglePass.Failure? {
        guard let defaults else { return nil }
        return LiveSinglePass.standAsideReason(
            defaults: defaults,
            cohereWillTranscribe: { KeyboardCohereNano.shared.willTranscribe(audioSeconds: audioSeconds) },
            parakeetWillTranscribe: { KeyboardParakeet.shared.willTranscribe(audioSeconds: audioSeconds) }
        )
    }

    @available(iOS 26.0, *)
    static func transcribe(_ url: URL, hints: [String], audioSeconds: Double) async throws -> KeyboardTranscriptResult {
        if let cohere = try await KeyboardCohereNano.shared.transcribe(url, audioSeconds: audioSeconds) {
            KeyboardSpeech.cancelWarmup()
            guard !cohere.text.isEmpty else { throw KeyboardSpeech.Failure.empty }
            noteLanguage(cohere.language)
            return KeyboardTranscriptResult(text: cohere.text, language: cohere.language, engine: cohere.engine)
        }
        // Failed or unavailable model: try Parakeet if already loaded, else Apple Speech
        // immediately on the same recording. The next keyboard opening can prewarm again.
        if let parakeet = try await KeyboardParakeet.shared.transcribe(url, audioSeconds: audioSeconds) {
            KeyboardSpeech.cancelWarmup()
            guard !parakeet.text.isEmpty else { throw KeyboardSpeech.Failure.empty }
            noteLanguage(parakeet.language)
            return KeyboardTranscriptResult(text: parakeet.text, language: parakeet.language, engine: parakeet.engine)
        }
        let started = Date()
        let (spoken, language) = try await KeyboardSpeech.transcribe(url, hints: hints)
        let text = try SpeechCheck.understood(spoken)
        if KeyboardParakeetSettings().isEnabled {
            KeyboardProbeLog.shared.write(String(
                format: "parakeet: dictation engine=apple transcribe=%.2f s audio=%.1f s %@",
                Date().timeIntervalSince(started), audioSeconds, KeyboardParakeet.memory().description
            ))
        }
        let engine = language.module == .dictation ? "Apple Speech (keyboard, DictationTranscriber)" : "Apple Speech (keyboard)"
        noteLanguage(language)
        return KeyboardTranscriptResult(text: text, language: language, engine: engine)
    }

    /// For Settings' Translate what I say, which checks the pair the keyboard translates.
    private static func noteLanguage(_ language: SpeechLanguage) {
        DictationTranslationSettings().noteKeyboardDictation(in: language.identifier, languages: LanguageSettings())
    }
}
