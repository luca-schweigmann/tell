import AVFAudio
import CoreMedia
import Foundation
import Speech
import TellShared

/// Live words from Apple's speech recognition while the keyboard records: the capture's 16-bit
/// chunks go to a `SpeechAnalyzer` as they arrive, its volatile results become the tentative
/// tail and its final ones the settled words. When the capture stops, `finalizeSinglePass`
/// finishes the same analyzer cleanly and reuses its final results; any doubt hands the
/// dictation back to the file pass (`KeyboardSpeech`). Its model must already be on the iPhone:
/// it never downloads one.
@available(iOS 26.0, macOS 26.0, *)
@MainActor
final class AppleLiveTranscriber: LiveSinglePassFinishing {
    enum Module: String {
        /// `SpeechTranscriber` with volatile and fast results.
        case speech
        /// `SpeechTranscriber` with volatile results only (the probe's comparison).
        case speechSlow
        /// `DictationTranscriber`'s progressive long dictation, for its languages.
        case dictation
    }

    var onUpdate: ((LiveTranscript) -> Void)?
    var onFailure: ((String) -> Void)?
    /// Every result as it came (probe and log): seconds since the first chunk, final, text,
    /// and the audio it covers.
    var onResult: ((_ at: TimeInterval, _ isFinal: Bool, _ text: String, _ start: Double, _ end: Double) -> Void)?

    private let locale: Locale
    private let module: Module
    private let contextualStrings: [String]
    private let inputFormat: AVAudioFormat
    private let log: (String) -> Void
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var pending: [Data] = []
    private var pendingBytes = 0
    private let queue = LiveAudioQueue<AnalyzerInput>()
    private var analyzer: SpeechAnalyzer?
    private var setup: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var accumulator = LiveTranscriptAccumulator()
    /// Hides the word `SpeechTranscriber` makes up before anything was said, as the dictation's
    /// own text does (`AppleSpeechModule.withoutInvented`).
    private var inventedWords: LiveInventedWords
    private var stopped = false
    private var finalizing = false
    /// Set once `analyzer.start(inputSequence:)` returned and the held audio was fed.
    private var started = false
    private var firstChunkAt: Date?
    /// Audio fed to the analyzer, in its own frames, for each buffer's start time.
    private var fedFrames: AVAudioFramePosition = 0
    /// Final results collected verbatim for the single-pass finish, checked like the file pass.
    private var speechFinals: [AppleSpeechSegment] = []
    /// Apple's other interpretations for each final speech segment, aligned with `speechFinals`.
    private var speechAlternatives: [[String]] = []
    private var dictationFinals: [String] = []
    private var readError: String?
    /// When the analyzer was ready, from `init`, for the log.
    private(set) var readyAfter: TimeInterval?
    private let createdAt = Date()

    /// Audio held while the analyzer gets ready; past this it gives up (`onFailure`).
    static let maximumPendingSeconds: Double = 6

    init?(
        locale: Locale,
        module: Module,
        sampleRate: Double,
        contextualStrings: [String] = [],
        log: @escaping (String) -> Void
    ) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else {
            return nil
        }
        self.locale = locale
        self.module = module
        self.contextualStrings = AppleSpeechContext.sanitized(contextualStrings)
        self.log = log
        inputFormat = format
        inventedWords = LiveInventedWords(
            sampleRate: sampleRate, quietAfter: AppleSpeechModule.quietAfterInvented(locale)
        )
        start()
    }

    private func start() {
        let locale = locale
        let module = module
        let input = queue.chunks
        let contextualStrings = contextualStrings
        setup = Task { [weak self] in
            let modules: [any SpeechModule]
            let speech: SpeechTranscriber?
            let dictation: DictationTranscriber?
            switch module {
            case .speech, .speechSlow:
                let options: Set<SpeechTranscriber.ReportingOption> = module == .speech
                    ? [.volatileResults, .fastResults, .alternativeTranscriptions]
                    : [.volatileResults, .alternativeTranscriptions]
                let transcriber = SpeechTranscriber(
                    locale: locale, transcriptionOptions: [], reportingOptions: options,
                    attributeOptions: [.audioTimeRange, .transcriptionConfidence]
                )
                speech = transcriber
                dictation = nil
                modules = [transcriber]
            case .dictation:
                let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
                speech = nil
                dictation = transcriber
                modules = [transcriber]
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
                self?.fail("no audio format for \(locale.identifier)")
                return
            }
            guard !Task.isCancelled else { return }
            // Lingering: the dictation's own transcription, right after, finds the model loaded.
            let analyzer = SpeechAnalyzer(
                modules: modules,
                options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
            )
            do {
                try await analyzer.prepareToAnalyze(in: format)
            } catch {
                // A prewarm cancelled while preparing frees its analyzer here, not on deinit.
                await analyzer.cancelAndFinishNow()
                self?.fail("prepare failed: \(Self.describe(error))")
                return
            }
            guard let self, !self.stopped else {
                await analyzer.cancelAndFinishNow()
                return
            }
            // User terms and field context, best effort, before any audio is analyzed. A slow
            // or failing context never delays the capture (the audio stays in `pending`).
            await AppleSpeechContext.apply(contextualStrings, to: analyzer)
            guard !self.stopped, !Task.isCancelled else {
                await analyzer.cancelAndFinishNow()
                return
            }
            self.analyzer = analyzer
            self.converter = format == self.inputFormat ? nil : AVAudioConverter(from: self.inputFormat, to: format)
            self.reading = Task { [weak self] in
                do {
                    if let speech {
                        for try await result in speech.results {
                            self?.receive(result)
                        }
                    } else if let dictation {
                        for try await result in dictation.results {
                            self?.receive(String(result.text.characters), isFinal: result.isFinal, range: result.range)
                        }
                    }
                } catch {
                    self?.resultsFailed(error)
                }
            }
            do {
                try await analyzer.start(inputSequence: input)
            } catch {
                self.fail("start failed: \(Self.describe(error))")
                return
            }
            guard !self.stopped else {
                await analyzer.cancelAndFinishNow()
                return
            }
            // Appends between setup and here stayed in `pending`, so all earlier audio is fed
            // before any later chunk: no gap and no reordered audio.
            self.analyzerFormat = format
            self.readyAfter = Date().timeIntervalSince(self.createdAt)
            self.log("live: \(module.rawValue) \(locale.identifier) ready in \(Int((self.readyAfter ?? 0) * 1000)) ms, \(Int(format.sampleRate)) Hz")
            // As one chunk: the queue has room for what comes next.
            let held = self.pending.reduce(into: Data()) { $0.append($1) }
            self.pending = []
            self.pendingBytes = 0
            self.feed(held)
            if !self.stopped { self.started = true }
        }
    }

    func append(_ pcm: Data) {
        guard !stopped, !finalizing, !pcm.isEmpty else { return }
        if firstChunkAt == nil { firstChunkAt = Date() }
        if module != .dictation { inventedWords.append(pcm) }
        guard analyzerFormat != nil else {
            pending.append(pcm)
            pendingBytes += pcm.count
            if Double(pendingBytes / 2) / inputFormat.sampleRate > Self.maximumPendingSeconds {
                fail("not ready after \(Int(Self.maximumPendingSeconds)) s of audio")
            }
            return
        }
        feed(pcm)
    }

    func stop() {
        guard !stopped else { return }
        teardown(cancelAnalyzer: true)
    }

    /// Ends the running input and finishes the same analyzer, returning its finals after the
    /// file pass's own quality checks. The caller bounds this with `LiveSinglePass.timeout`
    /// and calls `abortSinglePass` if it runs long.
    func finalizeSinglePass(audioURL: URL) async -> Swift.Result<DictationAlternatives.Resolution, LiveSinglePass.Failure> {
        guard !stopped, !finalizing else { return .failure(.unavailable) }
        guard started, analyzer != nil, reading != nil, pending.isEmpty, firstChunkAt != nil else {
            teardown(cancelAnalyzer: true)
            return .failure(.notReady)
        }
        finalizing = true
        onUpdate = nil
        let analyzer = self.analyzer
        let reading = self.reading
        queue.finish()
        var finalizeError: Error?
        do {
            try await analyzer?.finalizeAndFinishThroughEndOfInput()
        } catch {
            finalizeError = error
        }
        if finalizeError == nil, let reading {
            await reading.value
        }
        guard !stopped, !Task.isCancelled else {
            teardown(cancelAnalyzer: true)
            return .failure(.unavailable)
        }
        if let finalizeError {
            log("live: single-pass finalize failed: \(Self.describe(finalizeError))")
            teardown(cancelAnalyzer: true)
            return .failure(.error)
        }
        if readError != nil {
            log("live: single-pass results failed")
            teardown(cancelAnalyzer: true)
            return .failure(.error)
        }
        let speech = speechFinals
        let segmentAlternatives = speechAlternatives
        let dictation = dictationFinals
        let usesSpeech = module != .dictation
        let locale = locale
        teardown(cancelAnalyzer: false)
        do {
            let resolution: DictationAlternatives.Resolution
            if usesSpeech {
                let text = try await AppleSpeechModule.finalText(
                    speechSegments: speech, locale: locale, audioURL: audioURL
                )
                resolution = Self.applyRecogniserAlternatives(
                    to: text, segments: speech, segmentAlternatives: segmentAlternatives, locale: locale
                )
            } else {
                let text = try await AppleSpeechModule.finalText(
                    dictationSegments: dictation, audioURL: audioURL
                )
                resolution = .init(text: text, alternatives: [])
            }
            guard !resolution.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.empty)
            }
            return .success(resolution)
        } catch is SpeechCheck.NotUnderstood {
            return .failure(.empty)
        } catch {
            return .failure(.error)
        }
    }

    /// Called when the timeout won: stop the analyzer immediately, without waiting for it.
    func abortSinglePass() {
        teardown(cancelAnalyzer: true)
    }

    private func teardown(cancelAnalyzer: Bool) {
        stopped = true
        finalizing = false
        started = false
        onUpdate = nil
        onFailure = nil
        queue.finish()
        setup?.cancel()
        setup = nil
        reading?.cancel()
        reading = nil
        pending = []
        pendingBytes = 0
        analyzerFormat = nil
        converter = nil
        speechFinals = []
        speechAlternatives = []
        dictationFinals = []
        readError = nil
        let current = analyzer
        analyzer = nil
        if cancelAnalyzer, let current {
            Task { await current.cancelAndFinishNow() }
        }
    }

    private func feed(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0, let format = analyzerFormat,
              let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        source.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let target = source.int16ChannelData?[0] else { return }
            memcpy(target, base, frames * 2)
        }
        let buffers: [AVAudioPCMBuffer]
        if let converter {
            let capacity = AVAudioFrameCount((Double(frames) * format.sampleRate / inputFormat.sampleRate).rounded(.up) + 32)
            buffers = converter.convertAll(OneShotInput(source), capacity: capacity).outputs
        } else {
            buffers = [source]
        }
        for buffer in buffers {
            let start = CMTime(value: fedFrames, timescale: CMTimeScale(format.sampleRate))
            fedFrames += AVAudioFramePosition(buffer.frameLength)
            guard queue.add(AnalyzerInput(buffer: buffer, bufferStartTime: start)) else {
                return fail("recogniser fell behind")
            }
        }
    }

    private func receive(_ result: SpeechTranscriber.Result) {
        let raw = String(result.text.characters)
        if result.isFinal {
            let words = AppleSpeechTwoLanguage.words(in: result.text)
            speechFinals.append(AppleSpeechSegment(text: raw, words: words))
            speechAlternatives.append(result.alternatives.map { String($0.characters) })
            let mapped = words.map {
                InventedWords.Word(start: $0.start, end: $0.end, confidence: $0.confidence, text: $0.text)
            }
            let text = inventedWords.shown(raw, end: result.range.end.seconds, words: mapped)
            receive(text, isFinal: true, range: result.range)
        } else {
            let text = inventedWords.shown(raw, end: result.range.end.seconds, words: nil)
            receive(text, isFinal: false, range: result.range)
        }
    }

    private func receive(_ text: String, isFinal: Bool, range: CMTimeRange) {
        guard !stopped else { return }
        if isFinal, case .dictation = module {
            dictationFinals.append(text)
        }
        let at = firstChunkAt.map { Date().timeIntervalSince($0) } ?? 0
        onResult?(at, isFinal, text, range.start.seconds, range.end.seconds)
        onUpdate?(accumulator.apply(text, isFinal: isFinal))
    }

    /// Turns Apple's final alternatives into at most two concise chips for the keyboard strip,
    /// applying a personal-dictionary winner to `text` before it goes through the pipeline.
    private static func applyRecogniserAlternatives(
        to text: String,
        segments: [AppleSpeechSegment],
        segmentAlternatives: [[String]],
        locale: Locale
    ) -> DictationAlternatives.Resolution {
        let rawCandidates = zip(segments, segmentAlternatives).flatMap { segment, alternatives in
            DictationAlternatives.extract(primary: segment.text, alternatives: alternatives, limit: 8)
        }
        guard !rawCandidates.isEmpty else { return .init(text: text, alternatives: []) }
        return DictationAlternatives.resolve(
            insertedText: text, candidates: rawCandidates, dictionary: personalDictionaryTerms(locale: locale)
        )
    }

    /// The person's personal dictionary: listed vocabulary first, then the meant words of
    /// learned dictation fixes for this language.
    private static func personalDictionaryTerms(locale: Locale) -> [String] {
        var terms = CustomVocabularySettings().activeTerms
        let language = LanguageLearning.dictationCode(locale.identifier(.bcp47))
        if let journal = TypingJournal.sharedIfEnabled() {
            terms += journal.dictationCorrections(language: language).map(\.meant)
        }
        return terms
    }

    private func resultsFailed(_ error: Error) {
        if finalizing {
            readError = Self.describe(error)
            return
        }
        fail("results failed: \(Self.describe(error))")
    }

    private func fail(_ reason: String) {
        guard !stopped else { return }
        log("live: \(module.rawValue) gave up: \(reason)")
        let failure = onFailure
        teardown(cancelAnalyzer: true)
        failure?(reason)
    }

    nonisolated private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code) \(ns.localizedDescription)"
    }
}
