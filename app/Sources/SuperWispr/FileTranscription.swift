import AVFoundation
import Speech
import TellCore
import TellMCP

extension LocalSTT {
    @available(macOS 26, *)
    private static func appleSpeech(_ pcm: [Int16], profile: DictationProfile, terms: [String]) async throws -> Output {
        guard !pcm.isEmpty else { return Output(text: "", ms: 0, engine: "appleSpeech") }
        let start = Date()
        // Apple erkennt immer in genau einer Sprache: bei mehreren gewählten in der ersten
        let languages = LanguageSelection(profile.language)
        let requested = languages.codes.isEmpty ? Locale.current
            : Locale(identifier: languages.codes.count > 1 ? languages.codes[0] : profile.language)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested),
              await SpeechTranscriber.installedLocales.contains(locale),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)),
              let channel = buffer.int16ChannelData?[0] else { throw STTError.notReady }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBufferPointer { samples in
            if let data = samples.baseAddress { channel.update(from: data, count: samples.count) }
        }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [module])
        let context = AnalysisContext()
        context.contextualStrings[.general] = profile.vocabularySet.isEmpty ? terms : profile.vocabularySet
        try await analyzer.setContext(context)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        continuation.yield(AnalyzerInput(buffer: buffer))
        continuation.finish()
        async let text = module.results.reduce(into: "") { text, result in
            if result.isFinal { text += String(result.text.characters) }
        }
        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return Output(text: try await text, ms: Date().timeIntervalSince(start) * 1000, engine: "appleSpeech")
    }

    func recognizeProfile(_ pcm: [Int16], profile: DictationProfile?, terms: [String],
                          fileChunk: Bool = false) async throws -> Output {
        var choice = config
        if let profile {
            switch profile.sttEngine {
            case .cohere: choice.engine = .cohereNano
            case .parakeet: choice.engine = .parakeet
            case .appleSpeech:
                guard #available(macOS 26, *) else { throw STTError.notReady }
                let out = try await Self.appleSpeech(pcm, profile: profile, terms: terms)
                return fileChunk ? out : out.checked(LanguageSelection(profile.language))
            case .standard: break
            }
            choice.languages = LanguageSelection(profile.language)
            choice.mode = profile.fillersOff ? .clean : .verbatim
        }
        if choice.engine == .parakeet { try await loadOrDownload(allowDownload: false) }
        return try await transcribe(samples: Self.floats(pcm), boostTerms: terms, configuration: choice, fileChunk: fileChunk)
    }
}

enum FileTranscription {
    static let extensions = ["wav", "m4a", "mp3", "mp4", "mov", "aac", "flac"]

    struct Result: Sendable {
        let id: Int
        let text: String
        let audio: URL
        let source: String
    }

    enum Failure: LocalizedError {
        case tooLarge, tooLong, unsupported, unreadable, empty, notUnderstood, privateMode
        /// Erkannt, aber nicht gespeichert. Der Text reist mit, damit ihn der Aufrufer anbieten kann.
        case history(text: String)
        var errorDescription: String? {
            switch self {
            case .unsupported: "Wähle eine lokale Audio- oder Videodatei."
            case .tooLarge: "Die Datei darf höchstens 2 GiB groß sein."
            case .tooLong: "Die Tonspur darf höchstens zwei Stunden lang sein."
            case .unreadable: "Die Tonspur konnte nicht vollständig gelesen werden."
            case .empty: "Keine Sprache erkannt."
            case .notUnderstood: "Nicht verstanden: Der Text passt zu keiner gewählten Sprache."
            case .history: "Das Ergebnis konnte nicht gespeichert werden."
            case .privateMode: "Dateien können im Inkognitomodus nicht im Verlauf gespeichert werden."
            }
        }
    }

    static func decode(_ url: URL, sampleLimit: Int = 2 * 60 * 60 * 16_000) async throws -> [Int16] {
        guard url.isFileURL, extensions.contains(url.pathExtension.lowercased()) else { throw Failure.unsupported }
        let resolved = url.resolvingSymlinksInPath()
        guard extensions.contains(resolved.pathExtension.lowercased()),
              let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { throw Failure.unsupported }
        guard size <= 2 * 1024 * 1024 * 1024 else { throw Failure.tooLarge }
        let asset = AVURLAsset(url: resolved)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.unreadable }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw Failure.unreadable }
        defer { reader.cancelReading() }
        var samples = [Int16]()
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { throw Failure.unreadable }
            let count = CMBlockBufferGetDataLength(data)
            guard count.isMultiple(of: 2) else { throw Failure.unreadable }
            if count == 0 { continue }
            guard count / 2 <= sampleLimit - samples.count else { throw Failure.tooLong }
            var block = [Int16](repeating: 0, count: count / 2)
            let status = block.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: count, destination: $0.baseAddress!)
            }
            guard status == noErr else { throw Failure.unreadable }
            samples += block
        }
        guard reader.status == .completed, !samples.isEmpty else { throw Failure.unreadable }
        return samples
    }

    typealias Recognize = @Sendable ([Int16], DictationProfile?, [String]) async throws -> LocalSTT.Output
    static let local: Recognize = {
        try await LocalSTT.shared.recognizeProfile($0, profile: $1, terms: $2, fileChunk: true)
    }

    /// `languages` ohne Standardwert: Nur der Aufrufer kennt seine Einstellungen (App oder `TELL_DEFAULTS_SUITE` der CLI).
    static func run(_ url: URL, profile: DictationProfile?, original: HistoryItem? = nil, languages: LanguageSelection,
                    incognito: @MainActor @Sendable () -> Bool = { false },
                    makeSpool: @Sendable (URL) throws -> RecordingSpool = DeviceHistory.spool,
                    historyOverride: DictationHistory? = nil,
                    recognize: Recognize = FileTranscription.local) async throws -> Result {
        let privacy = AgentPrivacyStore()
        let locked = privacy.load().deviceOnly || (original?.id ?? 0) < 0
        let pcm = try await decode(url)
        let glossary = LocalGlossaryStore.shared.load()
        let terms = profile?.vocabularySet ?? []
        var pieces: [String] = []
        var ms = 0.0
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            let end = min(offset + 16_000 * 30, pcm.count)
            var chunk = Array(pcm[offset..<end])
            if end < pcm.count, let cut = StreamCut.cutPoint(chunk), cut > 0, cut < chunk.count {
                chunk.removeLast(chunk.count - cut)
            }
            offset += chunk.count
            let result = try await recognize(chunk, profile, terms)
            ms += result.ms
            if !result.text.isEmpty { pieces.append(result.text) }
        }
        let raw = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (profile.map { LanguageSelection($0.language) } ?? languages).foreignScript(in: raw) == nil else { throw Failure.notUnderstood }
        let text = profile?.process(raw, terms: glossary.terms, aliases: glossary.aliases)
            ?? LocalPostprocess.process(raw, terms: glossary.terms, aliases: glossary.aliases)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.empty }
        try Task.checkCancellation()
        guard await !incognito() else { throw Failure.privateMode }
        let deviceOnly = locked || privacy.load().deviceOnly
        let history = historyOverride ?? (deviceOnly ? DeviceHistory.history : DictationHistory.shared)
        let audio: URL
        let reuseOriginal = original != nil && deviceOnly == DeviceHistory.protected(url)
        if reuseOriginal {
            audio = url
        } else {
            guard let spool = try? makeSpool(deviceOnly ? DeviceHistory.directory : RecordingStore.dir) else {
                throw Failure.history(text: text)
            }
            for index in stride(from: 0, to: pcm.count, by: 32_000) {
                spool.append(Array(pcm[index..<min(index + 32_000, pcm.count)]))
                spool.flushNow()
            }
            let finalized = spool.finish()
            guard let file = finalized.url, finalized.complete else {
                spool.discard()
                throw Failure.history(text: text)
            }
            audio = RecordingStore.markDone(file)
        }
        var saved = false
        defer {
            if !saved && !reuseOriginal { try? FileManager.default.removeItem(at: audio) }
        }
        try Task.checkCancellation()
        guard await !incognito() else { throw Failure.privateMode }
        let source = original?.sourceFile ?? (original == nil ? url.lastPathComponent : "Diktat")
        guard let id = history.record(app: original?.app, mode: original == nil ? "file" : "reprocess",
                                      raw: raw, text: text, sttMs: ms, polishMs: nil,
                                      recording: audio.lastPathComponent, sourceFile: source) else { throw Failure.history(text: text) }
        saved = true
        return Result(id: deviceOnly ? -id : id, text: text, audio: audio, source: source)
    }
}
