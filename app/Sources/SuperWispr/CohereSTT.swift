import CohereMetal
import FluidAudio
import Foundation
import TellCore

// Cohere Transcribe 2.0 Nano als zweite Erkennung neben Parakeet. Zwei Wege zum selben Modell: Metal-4-Kernel
// (`CohereMetal`, ab macOS 26, mit Wortzeiten) und CoreML auf der Neural Engine (FluidAudio, ab macOS 14).
// Messung und Entscheidung: `bench/real/cohere-transcribe-2-nano.md`. Jeder Fehler hier endet bei Parakeet
// (`LocalSTT.transcribe`), nie in einem verlorenen Diktat.

/// Welche Erkennung arbeitet
enum ASREngine: String, CaseIterable, Identifiable, Sendable {
    case parakeet, cohereNano
    var id: String { rawValue }
    var title: String {
        switch self {
        case .parakeet: return "Standard"
        case .cohereNano: return "Cohere 2.0 Nano"
        }
    }
    static let defaultsKey = "asrEngine"
}

/// `clean` lässt Füllwörter und Wiederholungen weg, `verbatim` schreibt wie gesprochen
enum CohereTranscriptMode: String, CaseIterable, Identifiable, Sendable {
    case clean, verbatim
    var id: String { rawValue }
    var title: String { self == .clean ? "Bereinigt" : "Wörtlich" }
    static let defaultsKey = "cohereTranscriptMode"
}

/// `auto` oder eine der 14 Sprachen des Modells (ISO 639-1)
enum CohereLanguage: String, CaseIterable, Identifiable, Sendable {
    case auto, ar, de, el, en, es, fr, it, ja, ko, nl, pl, pt, vi, zh
    var id: String { rawValue }
    var title: String {
        self == .auto ? "Automatisch" : Locale(identifier: "de_DE").localizedString(forLanguageCode: rawValue) ?? rawValue
    }
    static let defaultsKey = "cohereLanguage"
}

/// Alles, was eine Erkennung über die Wahl wissen muss (aus den UserDefaults, ohne Main Actor)
struct CohereConfig: Equatable, Sendable {
    var engine: ASREngine
    var mode: CohereTranscriptMode = .clean
    var language: CohereLanguage = .auto

    /// Standard von `LocalSTT`: Benches und Selftest rechnen immer mit Parakeet, nur App und Probe folgen den Einstellungen
    static let parakeet = CohereConfig(engine: .parakeet)

    /// Rein, testbar. Nie gewählt (bestehende Installation): Cohere nur, wenn ein Cohere-Modell auf der Platte liegt.
    static func engine(stored: String?, cohereInstalled: Bool) -> ASREngine {
        stored.flatMap(ASREngine.init(rawValue:)) ?? (cohereInstalled ? .cohereNano : .parakeet)
    }

    static func current(_ defaults: UserDefaults = .standard, paths: CohereModelPaths = .standard) -> CohereConfig {
        CohereConfig(engine: engine(stored: defaults.string(forKey: ASREngine.defaultsKey), cohereInstalled: paths.installed),
                     mode: defaults.string(forKey: CohereTranscriptMode.defaultsKey).flatMap(CohereTranscriptMode.init(rawValue:)) ?? .clean,
                     language: defaults.string(forKey: CohereLanguage.defaultsKey).flatMap(CohereLanguage.init(rawValue:)) ?? .auto)
    }

    /// Die Einstellungen eines Headless-Laufs: `TELL_DEFAULTS_SUITE` (Tests, dieselbe Suite wie die `tell` CLI), sonst die der App
    static func headlessDefaults(environment: [String: String] = ProcessInfo.processInfo.environment) -> UserDefaults {
        environment["TELL_DEFAULTS_SUITE"].flatMap { $0.isEmpty ? nil : UserDefaults(suiteName: $0) } ?? .standard
    }
}

enum CohereBackend: String, Sendable {
    case metal, coreML
    /// Name in `tell status` und in `LocalSTT.Output.engine`
    var statusName: String { self == .metal ? "cohere-nano-metal" : "cohere-nano-coreml" }
}

/// Wo die beiden Modellpakete liegen (`<home>/models/…`)
struct CohereModelPaths: Sendable {
    var models: URL
    static var standard: CohereModelPaths { CohereModelPaths(models: SuperWisprHome.models) }

    static let metalName = "cohere-transcribe-2.0-nano-metal"
    static let coreMLName = "cohere-transcribe-2.0-nano-coreml"
    static let metalRequired = ["weights.bin", "index.json", "vocab.json"]
    static let coreMLEncoder = "q8/cohere_encoder.mlmodelc"
    static let coreMLDecoder = "f16/cohere_decoder_cache_external_v3.mlmodelc"
    static let coreMLVocab = "f16/vocab.json"
    static let coreMLRequired = [coreMLEncoder, coreMLDecoder, coreMLVocab]

    var metalDir: URL { models.appendingPathComponent(Self.metalName, isDirectory: true) }
    var coreMLDir: URL { models.appendingPathComponent(Self.coreMLName, isDirectory: true) }

    private static func complete(_ dir: URL, _ files: [String]) -> Bool {
        // halb geladener Ordner (Marker) zählt nie
        !FileManager.default.fileExists(atPath: LocalSTT.downloadMarker(for: dir).path)
            && files.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }
    var metalComplete: Bool { Self.complete(metalDir, Self.metalRequired) }
    var coreMLComplete: Bool { Self.complete(coreMLDir, Self.coreMLRequired) }
    var installed: Bool { metalComplete || coreMLComplete }
    /// Wortzeiten gibt es nur mit den Ausrichtungsköpfen des Metal-Pakets
    var metalHasAlignment: Bool { FileManager.default.fileExists(atPath: metalDir.appendingPathComponent("alignment.json").path) }
}

/// Ergebnis eines Cohere-Laufs
struct CohereResult: Sendable {
    var text: String
    var ms: Double
    var backend: CohereBackend
    var words: [CohereWord] = []
}

struct CohereWord: Equatable, Sendable {
    var text: String
    var start: Double
    var end: Double
}

/// Hinter `LocalSTT`; im Selftest durch eine Attrappe ersetzt
protocol CohereRecognizing: Sendable {
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult
    var loadedBackend: CohereBackend? { get async }
    var hasWordTimes: Bool { get async }
    func warmUp() async
}

actor CohereSTT: CohereRecognizing {
    static let shared = CohereSTT()

    enum Failure: Error, LocalizedError {
        case noModel, loading, loadFailed(String), hung, truncated, looping, empty
        var errorDescription: String? {
            switch self {
            case .noModel: return "kein Cohere-Modell auf diesem Mac"
            case .loading: return "Cohere lädt noch"
            case .loadFailed(let why): return "Cohere lädt nicht: \(why)"
            case .hung: return "Cohere hängt"
            case .truncated: return "Cohere hat die Ausgabe abgeschnitten"
            case .looping: return "Cohere wiederholt sich"
            case .empty: return "Cohere lieferte keinen Text"
            }
        }
    }

    /// Ist Parakeet geladen, wartet ein Diktat höchstens so lange auf Cohere (das Laden läuft danach weiter)
    static let loadPatience: TimeInterval = 5
    /// Nach einem Ladefehler frühestens so spät neu versuchen (sonst kostet jedes Diktat einen Ladeversuch)
    static let retryAfter: TimeInterval = 60

    /// Zum Messen: `SUPERWISPR_COHERE_BACKEND=coreml|metal` nimmt nur diesen Weg
    static var forcedBackend: CohereBackend? {
        switch ProcessInfo.processInfo.environment["SUPERWISPR_COHERE_BACKEND"]?.lowercased() {
        case "metal": return .metal
        case "coreml": return .coreML
        default: return nil
        }
    }

    static var metal4Available: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    /// Rein, testbar: Wege in Wunschreihenfolge. Metal (schneller, mit Wortzeiten) ab macOS 26, sonst CoreML.
    static func backends(metal: Bool, coreML: Bool, metal4: Bool, forced: CohereBackend? = nil) -> [CohereBackend] {
        var out: [CohereBackend] = []
        if metal, metal4 { out.append(.metal) }
        if coreML { out.append(.coreML) }
        if let forced { out = out.filter { $0 == forced } }
        return out
    }

    private struct Loaded: @unchecked Sendable {
        var backend: CohereBackend
        var metal: CohereTranscriber? = nil
        var coreML: CoherePipeline.LoadedModels? = nil
        var pipeline: CoherePipeline? = nil
        var wordTimes = false
    }

    private let paths: @Sendable () -> CohereModelPaths
    private var gate = ModelLoadGate<Loaded>()
    private var loaded: Loaded?
    private var failure: (message: String, at: Date)?
    private(set) var lastError: String?
    private(set) var loadMs: Double = 0

    init(paths: @escaping @Sendable () -> CohereModelPaths = { .standard }) { self.paths = paths }

    var loadedBackend: CohereBackend? { loaded?.backend }
    var hasWordTimes: Bool { loaded?.wordTimes ?? false }

    /// Geladenes Modell freigeben (andere Erkennung gewählt) und Fehler vergessen
    func unload() async {
        let old = loaded
        loaded = nil
        failure = nil
        lastError = nil
        let previous = gate
        gate = ModelLoadGate<Loaded>()
        await previous.invalidate()
        // nicht warten: hängt ein Lauf auf der GPU, wartete die Freigabe mit ihm
        if let metal = old?.metal { Task.detached { await metal.unload() } }
    }

    /// Laden (oder den laufenden Lauf abwarten). `timeout` abgelaufen: das Laden geht weiter, der nächste Aufruf nimmt es.
    @discardableResult
    func prepare(timeout: TimeInterval = LocalSTT.loadTimeout) async throws -> CohereBackend {
        if let loaded { return loaded.backend }
        if let failure, Date().timeIntervalSince(failure.at) < Self.retryAfter { throw Failure.loadFailed(failure.message) }
        let paths = paths()
        let order = Self.backends(metal: paths.metalComplete, coreML: paths.coreMLComplete, metal4: Self.metal4Available,
                                  forced: Self.forcedBackend)
        guard !order.isEmpty else { throw Failure.noModel }
        let current = gate
        do {
            let t0 = Date()
            let result = try await current.load(timeout: timeout) { try await Self.load(order, paths: paths) }
            // währenddessen entladen: das Ergebnis zählt nicht mehr
            guard current === gate else { throw Failure.loading }
            if loaded == nil {
                loaded = result
                loadMs = Date().timeIntervalSince(t0) * 1000
                NSLog("Tell: Cohere 2.0 Nano geladen (%@) in %.0f ms", result.backend.statusName, loadMs)
            }
            failure = nil
            lastError = nil
            return result.backend
        } catch ModelLoadGate<Loaded>.Failure.timedOut {
            throw Failure.loading
        } catch let f as Failure {
            throw f
        } catch {
            failure = (error.localizedDescription, Date())
            lastError = error.localizedDescription
            throw Failure.loadFailed(error.localizedDescription)
        }
    }

    /// Wege der Reihe nach; scheitert Metal (Datei kaputt, GPU), kommt CoreML dran
    private static func load(_ order: [CohereBackend], paths: CohereModelPaths) async throws -> Loaded {
        var last: Error = Failure.noModel
        for backend in order {
            do {
                switch backend {
                case .metal:
                    let t = try CohereTranscriber(folder: paths.metalDir)
                    try await t.keepWarm()
                    return Loaded(backend: .metal, metal: t, wordTimes: paths.metalHasAlignment)
                case .coreML:
                    let dir = paths.coreMLDir
                    let decoder = dir.appendingPathComponent("f16", isDirectory: true)
                    let models = try await CoherePipeline.loadModels(
                        encoderDir: dir.appendingPathComponent("q8", isDirectory: true), decoderDir: decoder,
                        vocabDir: decoder, model: .transcribe2Nano, decoderVariant: .v3)
                    let pipeline = CoherePipeline()
                    // erste Vorhersage auf der Neural Engine ist langsam
                    _ = try await pipeline.transcribe(audio: [Float](repeating: 0, count: 16_000), models: models,
                                                      language: .german, transcriptMode: .clean)
                    return Loaded(backend: .coreML, coreML: models, pipeline: pipeline)
                }
            } catch {
                last = error
                NSLog("Tell: Cohere (%@) lädt nicht: %@", backend.statusName, error.localizedDescription)
            }
        }
        throw last
    }

    /// Frist je Lauf (gemessen: 100 s Audio in 0,2 s auf Metal, 1,6 s auf der Neural Engine)
    static func deadline(audioSeconds: Double) -> TimeInterval { 10 + 0.1 * audioSeconds }

    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval) async throws -> CohereResult {
        _ = try await prepare(timeout: loadTimeout)
        guard let model = loaded else { throw Failure.loading }
        let t0 = Date()
        let seconds = Double(samples.count) / 16_000
        let res = await LocalSTT.withBudget(ms: Self.deadline(audioSeconds: seconds) * 1000) { () async -> Result<CohereResult, Error> in
            do { return .success(try await Self.run(model, samples, config)) } catch { return .failure(error) }
        }
        switch res {
        case .done(.success(var r)):
            r.ms = Date().timeIntervalSince(t0) * 1000
            return r
        case .done(.failure(let e)):
            lastError = e.localizedDescription
            throw e
        case .timedOut:
            // der hängende Lauf hält das Modell fest: nicht dahinter anstellen
            await unload()
            failure = (Failure.hung.localizedDescription, Date())
            lastError = Failure.hung.localizedDescription
            throw Failure.hung
        }
    }

    private static func run(_ model: Loaded, _ samples: [Float], _ config: CohereConfig) async throws -> CohereResult {
        if let metal = model.metal {
            let mode: Engine.Mode = config.mode == .clean ? .clean : .verbatim
            let language = config.language.rawValue
            let timed = model.wordTimes && config.language != .ja && config.language != .zh
            let r = try await metal.transcribe(samples, mode: mode, language: language, timestamps: timed)
            return CohereResult(text: r.text, ms: 0, backend: .metal,
                                words: r.words.map { CohereWord(text: $0.text, start: $0.start, end: $0.end) })
        }
        guard let models = model.coreML, let pipeline = model.pipeline else { throw Failure.noModel }
        let r = try await pipeline.transcribeLong(
            audio: samples, models: models,
            language: config.language == .auto ? nil : CohereAsrConfig.Language(rawValue: config.language.rawValue),
            transcriptMode: config.mode == .clean ? .clean : .verbatim,
            chunking: .pauseAligned(maxSeconds: 20, searchSeconds: 10), skipSilentWindows: true, maxConcurrency: 1)
        // nie still kürzen und keine Schleife ausliefern: Parakeet übernimmt
        if r.cappedWindows > 0 { throw Failure.truncated }
        if Engine.hasLoop(r.text) { throw Failure.looping }
        return CohereResult(text: r.text, ms: 0, backend: .coreML)
    }

    /// Beim Tastendruck nach längerer Pause: GPU bzw. Neural Engine einmal anstoßen
    func warmUp() async {
        guard let model = loaded else { return }
        if let metal = model.metal { try? await metal.keepWarm() }
        else if let models = model.coreML, let pipeline = model.pipeline {
            _ = try? await pipeline.transcribe(audio: [Float](repeating: 0, count: 8_000), models: models,
                                               language: .german, transcriptMode: .clean)
        }
    }

    /// Wortzeiten auf die Wörter des Textes legen (Form wie Parakeet: ein „Token“ je Wort mit führendem Leerzeichen).
    /// Der Text bleibt vollständig: Wörter ohne eigene Zeit (reine Satzzeichen) erben das Ende davor.
    static func timedPieces(text: String, words: [CohereWord]) -> (pieces: [String], times: [(start: Double, end: Double)]) {
        guard !words.isEmpty else { return ([], []) }
        var pieces: [String] = [], times: [(start: Double, end: Double)] = []
        var next = 0
        var last = 0.0
        for part in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            if next < words.count, words[next].text == part.precomposedStringWithCompatibilityMapping {
                times.append((words[next].start, words[next].end))
                last = words[next].end
                next += 1
            } else {
                times.append((last, last))
            }
            pieces.append(" " + part)
        }
        return (pieces, times)
    }

    // MARK: CoreML-Modell laden (1 Klick in Einstellungen › Sprache)

    static let downloadSizeMB = 530

    /// `q8/cohere_encoder.mlmodelc`, `f16/cohere_decoder_cache_external_v3.mlmodelc` und `f16/vocab.json` von
    /// FluidInference. Geladen wird in einen Nebenordner, erst vollständig wird er zum Modellordner (Umbenennen).
    /// Abbruch oder Fehler räumen Nebenordner und Marker weg; ein Absturz hinterlässt nur sie, nie ein halbes Modell.
    static func downloadCoreMLModel(
        paths: CohereModelPaths = .standard,
        fetch: (@Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        let target = paths.coreMLDir
        let marker = LocalSTT.downloadMarker(for: target)
        if paths.coreMLComplete { return }
        let staging = paths.models.appendingPathComponent("\(CohereModelPaths.coreMLName).partial", isDirectory: true)
        let meter = ProgressMeter(onProgress)
        meter.report(0)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data().write(to: marker)
            NSLog("Tell: Cohere-Modell wird einmalig geladen nach %@", target.path)
            try await (fetch ?? fetchFromHub)(staging) { meter.report(min(0.99, $0)) }
            try Task.checkCancellation()
            let missing = CohereModelPaths.coreMLRequired.filter { !fm.fileExists(atPath: staging.appendingPathComponent($0).path) }
            guard missing.isEmpty else {
                throw LocalSTT.STTError.modelsMissing("\(target.path) (unvollständig: \(missing.joined(separator: ", ")))")
            }
            if (try? fm.attributesOfItem(atPath: target.path)) != nil { try fm.removeItem(at: target) }
            try fm.moveItem(at: staging, to: target)
            try fm.removeItem(at: marker)
            meter.report(1)
        } catch {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: marker)
            throw error
        }
    }

    private static let fetchFromHub: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void = { dir, progress in
        // Encoder ist gut zwei Drittel der Bytes
        let split = 0.68
        try await ModelHub.download(.cohereTranscribe2NanoCoreml, subdirectory: CohereModelPaths.coreMLEncoder, to: dir,
                                    progressHandler: { progress($0.fractionCompleted * split) })
        try Task.checkCancellation()
        try await ModelHub.download(.cohereTranscribe2NanoCoreml, subdirectory: "f16", to: dir,
                                    progressHandler: { progress(split + $0.fractionCompleted * (1 - split)) },
                                    shouldSkip: { !($0.hasPrefix(CohereModelPaths.coreMLDecoder) || $0 == CohereModelPaths.coreMLVocab) })
    }
}
