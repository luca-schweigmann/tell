import Foundation
import UIKit

/// Settings › Dictation › Model: Cohere Transcribe 2.0 Nano in the app: downloaded and loaded
/// beside the engine that dictates meanwhile, used for what Tell records once it's ready, and
/// freed when Tell is idle in the background.
extension DictationController {
    // MARK: - Which language Cohere takes

    /// The language (BCP 47) of the steps after recognition while Cohere dictates, or nil while
    /// it doesn't: off, a dictation language it doesn't know, or a load that ended Tell
    /// (`ParakeetLoadGuard`, until Try again).
    nonisolated static func cohereNanoLanguage(
        settings: CohereNanoSettings = CohereNanoSettings(),
        wanted: String? = wantedLanguage(),
        setAside: Bool = ParakeetLoadGuard(model: CohereNanoTranscriber.loadGuardModel).lastLoadWasInterrupted
    ) -> String? {
        setAside ? nil : settings.dictationLanguage(wanted: wanted)
    }

    /// Cohere is picked, on the iPhone and may dictate: Parakeet Ultra isn't loaded over it.
    nonisolated static var cohereNanoTakesDictation: Bool {
        cohereNanoLanguage() != nil && CohereNanoModel.hasCachedModel()
    }

    static func cohereNanoTranscriber(language: String) -> CohereNanoTranscriber {
        CohereNanoTranscriber(language: language) {
            await DictationController.cohereNanoFallbacks(language: language)
        }
    }

    /// What dictates a recording Cohere couldn't: a Parakeet model that's already on the iPhone,
    /// knows the language and fits in memory, then the engine Tell uses without Cohere. Nothing
    /// here downloads a model in the middle of a dictation.
    static func cohereNanoFallbacks(language: String) async -> [any LocalTranscribing] {
        var fallbacks: [any LocalTranscribing] = []
        let available = UInt64(max(0, os_proc_available_memory()))
        if ParakeetUltraModel.isDownloaded(), ParakeetUltraTranscriber.isCompiled,
           MultilingualParakeetSettings.supports(language),
           ParakeetUltraTranscriber.hasRoomToLoad(available: available) {
            fallbacks.append(ParakeetUltraTranscriber(language: language))
        }
        if SpeechLanguagePicker.isEnglish(language), ParakeetTranscriber.hasCachedModel,
           ParakeetTranscriber.hasRoomToLoad(available: available) {
            fallbacks.append(ParakeetTranscriber())
        }
        let usual = await transcriberWithoutCohere()
        if !(usual is ParakeetTranscriber) || ParakeetTranscriber.hasCachedModel {
            fallbacks.append(usual)
        }
        return fallbacks
    }

    // MARK: - Getting it ready

    /// At launch: true when Cohere loads now, downloaded and compiled for this iOS. Otherwise
    /// Tell gets ready with its usual engine, and the download or a first load runs beside it.
    func prepareCohereNanoAtLaunch() -> Bool {
        let loads = ParakeetLoadGuard(model: CohereNanoTranscriber.loadGuardModel)
        loads.noteLaunch()
        guard CohereNanoSettings().isEnabled else { return false }
        if loads.lastLoadWasInterrupted {
            cohereDownload.fail(CohereNanoTranscriber.setAsideMessage)
        }
        guard Self.multilingualStep(
            language: Self.cohereNanoLanguage(),
            downloaded: CohereNanoModel.hasCachedModel(),
            compiled: CohereNanoTranscriber.isCompiled
        ) == .dictate else {
            startCohereNanoDownloadIfWanted()
            return false
        }
        engine = .cohereNano
        prepareModel()
        return true
    }

    func startCohereNanoDownloadIfWanted() {
        guard UIApplication.shared.applicationState != .background,
              CohereNanoSettings().isEnabled,
              !cohereDownload.isDownloaded else { return }
        KeyboardProbeLog.shared.write("cohere download: start")
        downloadNetwork.watch()
        cohereDownload.start()
    }

    func useMobileDataForCohereNano() {
        downloadNetwork.allowMobileData(for: .cohereNano)
        startCohereNanoDownloadIfWanted()
    }

    /// Once an engine is ready, and once the download finishes: downloads Cohere, or loads it
    /// beside the engine that dictates.
    func syncCohereNano() {
        guard CohereNanoSettings().isEnabled else {
            cohereDownload.settle()
            return
        }
        guard cohereDownload.isDownloaded else {
            startCohereNanoDownloadIfWanted()
            return
        }
        guard let language = Self.cohereNanoLanguage() else {
            if !cohereDownload.isFailed { cohereDownload.settle() }
            return
        }
        if engine == .cohereNano, isModelReady {
            cohereDownload.settle()
        } else {
            loadCohereNanoBeside(language: language)
        }
    }

    /// Loads Cohere while the engine Tell has keeps dictating, and switches to it once it's
    /// loaded. A failure keeps that engine and says why. Only while no other preparation runs.
    /// A load that a switch away replaced can't be stopped inside Core ML: a switch back waits
    /// for it to end, so two never share the memory, and then loads its own.
    func loadCohereNanoBeside(language: String, candidate preset: (any LocalTranscribing)? = nil) {
        guard phase != .preparingModel, cohereNanoBesideLoad?.generation != modelPrepGeneration else { return }
        let replaced = cohereNanoBesideLoad?.task
        modelPrepGeneration &+= 1
        let prepGen = modelPrepGeneration
        cohereDownload.loading()
        let backgroundTime = BackgroundTime("Prepare Cohere")
        let task = Task {
            defer {
                backgroundTime.end()
                if self.cohereNanoBesideLoad?.generation == prepGen { self.cohereNanoBesideLoad = nil }
            }
            await replaced?.value
            guard self.modelPrepGeneration == prepGen else {
                self.dropCohereNanoLoad(prepGen)
                return
            }
            let candidate: any LocalTranscribing = preset ?? Self.cohereNanoTranscriber(language: language)
            do {
                try await candidate.prepare { _ in }
                let languageName = await candidate.languageName
                let languageID = await candidate.languageIdentifier
                guard self.modelPrepGeneration == prepGen else {
                    self.dropCohereNanoLoad(prepGen)
                    return
                }
                self.transcriber = candidate
                self.engine = candidate.engine
                self.transcriptionLanguage = languageName
                self.transcriptionLanguageID = languageID
                self.languageOffer = nil
                self.isModelReady = true
                self.keyboardBridge.setModelInstalled(true)
                self.transition(model: .ready)
                self.cohereDownload.settle()
                self.publishKeyboardSnapshot()
            } catch {
                guard self.modelPrepGeneration == prepGen else {
                    self.dropCohereNanoLoad(prepGen)
                    return
                }
                self.cohereNanoFailedToLoad(error)
            }
        }
        cohereNanoBesideLoad = (prepGen, task)
    }

    /// The status belongs to the newest load: a replaced one that ends late leaves it alone.
    private func dropCohereNanoLoad(_ generation: UInt64) {
        guard cohereNanoBesideLoad?.generation == generation else { return }
        cohereDownload.dropLoad()
    }

    /// Cohere didn't load. Missing files download again; anything else sets it aside until Try
    /// again, so Tell doesn't try at every launch.
    func cohereNanoFailedToLoad(_ error: Error) {
        guard CohereNanoSettings().isEnabled, !(error is CancellationError) else {
            cohereDownload.settle()
            return
        }
        if (error as? CohereNanoTranscriber.TranscriberError) == .notDownloaded {
            cohereDownload.settle()
            startCohereNanoDownloadIfWanted()
            return
        }
        KeyboardProbeLog.shared.write("cohere load failed: \(error) \(KeyboardProbeLog.memory())")
        ParakeetLoadGuard(model: CohereNanoTranscriber.loadGuardModel).setAside()
        cohereDownload.fail(UserFacingError.message(for: error, context: .model))
    }

    func retryCohereNano() {
        ParakeetLoadGuard(model: CohereNanoTranscriber.loadGuardModel).forget()
        cohereDownload.settle()
        if cohereDownload.isDownloaded {
            syncCohereNano()
        } else {
            downloadNetwork.watch()
            cohereDownload.restart()
        }
    }

    // MARK: - Settings

    /// `deletingModel` (off only): a complete download goes too, nothing else does.
    func setCohereNano(enabled: Bool, deletingModel: Bool = false) {
        guard CohereNanoSettings().isEnabled != enabled else { return }
        downloadNetwork.forgetMobileData(for: .cohereNano)
        CohereNanoSettings().isEnabled = enabled
        cohereNanoChanged(deletingModel: deletingModel)
    }

    /// On: Cohere downloads and loads beside the engine that dictates. Off: the download stops
    /// (deleted unless complete, so a switch back needs none, or always for `deletingModel`) and Tell prepares its usual engine
    /// if Cohere was the one dictating (now, or once the dictation in flight is done).
    func cohereNanoChanged(deletingModel: Bool = false) {
        if CohereNanoSettings().isEnabled {
            ParakeetLoadGuard(model: CohereNanoTranscriber.loadGuardModel).forget()
            cohereDownload.settle()
            if isModelReady || phase == .preparingModel {
                syncCohereNano()
                return
            }
        } else {
            let download = cohereDownload
            Task {
                await download.stop()
                // On again meanwhile: the files are wanted.
                guard !CohereNanoSettings().isEnabled else { return }
                if deletingModel {
                    CohereNanoModel.remove()
                } else {
                    CohereNanoModel.removeUnlessComplete()
                }
            }
            if engine != .cohereNano, isModelReady, phase != .preparingModel {
                // Cohere wasn't dictating: drop a load of it beside the engine that is.
                modelPrepGeneration &+= 1
                syncMultilingualParakeet()
                return
            }
        }
        switch phase {
        case .recording, .transcribing, .requestingPermission:
            pendingLanguagePreparation = true
        case .modelRequired, .preparingModel, .ready, .failed:
            prepareModel()
        }
    }

    /// Another Cohere language: the steps after recognition follow it, so Tell gets ready anew
    /// (now, or once the dictation in flight is done).
    func cohereLanguageChanged() {
        guard CohereNanoSettings().isEnabled else { return }
        switch phase {
        case .recording, .transcribing, .requestingPermission:
            pendingLanguagePreparation = true
        case .modelRequired, .preparingModel, .ready, .failed:
            prepareModel()
        }
    }

    // MARK: - Memory

    /// Frees the speech model's memory (Cohere's; the other engines keep theirs) while Tell has
    /// nothing to do in the background: no warm microphone, dictation or meeting. The next
    /// recording loads it again.
    func releaseIdleSpeechModel() {
        guard isInBackground, !warmSession.isWarm, !capture.isBusy,
              !(isMeetingRecording?() ?? false) else { return }
        let active = transcriber
        Task { await active.unload() }
    }
}
