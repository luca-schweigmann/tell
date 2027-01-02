import CohereMetal
import CryptoKit
import FluidAudio
import Foundation
import TellCore

// Cohere Transcribe 2.0 Nano als zweite Erkennung neben Parakeet. Zwei Wege zum selben Modell: Metal-4-Kernel
// (`CohereMetal`, ab macOS 26, mit Wortzeiten) und CoreML auf der Neural Engine (FluidAudio, ab macOS 14).
// Messung und Entscheidung: `bench/real/cohere-transcribe-2-nano.md`. Jeder Fehler hier endet bei Parakeet
// (`LocalSTT.transcribe`), nie in einem verlorenen Diktat.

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
    /// Gespeichert wird die ganze Wahl (`LanguageSelection`): `auto`, `de` oder `de,en`
    static let defaultsKey = "cohereLanguage"
}

extension LanguageSelection {
    /// Für Knöpfe und Menüs: „Automatisch“, „Deutsch, Englisch“, „4 Sprachen“
    var title: String {
        let names = codes.map { CohereLanguage(rawValue: $0)?.title ?? Locale(identifier: "de_DE").localizedString(forIdentifier: $0) ?? $0 }
        return names.isEmpty ? CohereLanguage.auto.title : names.count > 2 ? "\(names.count) Sprachen" : names.joined(separator: ", ")
    }
}

/// Alles, was eine Erkennung über die Wahl wissen muss (aus den UserDefaults, ohne Main Actor)
struct CohereConfig: Equatable, Sendable {
    var engine: ASREngine
    var mode: CohereTranscriptMode = .clean
    var languages = LanguageSelection()
    /// Was die Engine bekommt: genau eine gewählte Sprache fest, sonst `auto`
    var language: CohereLanguage { CohereLanguage(rawValue: languages.engineLanguage) ?? .auto }

    /// Standard von `LocalSTT`: Benches und Selftest rechnen immer mit Parakeet, nur App und Probe folgen den Einstellungen
    static let parakeet = CohereConfig(engine: .parakeet)

    /// Ausgangswahl vor der einmaligen Migration beim App-Start.
    /// 1. Explizit gespeichert (`stored`): immer respektieren.
    /// 2. Cohere liegt auf der Platte: Cohere nutzen.
    /// 3. Frischer Erststart auf macOS 26+ (kein Parakeet lokal): Cohere Metal 4 als Standard.
    /// 4. Vor dem App-Start behält die CLI sonst die bisherige Wahl.
    static func engine(stored: String?, cohereInstalled: Bool,
                       metal4Available: Bool = false, parakeetInstalled: Bool = true) -> ASREngine {
        if let explicit = stored.flatMap(ASREngine.init(rawValue:)) { return explicit }
        if cohereInstalled { return .cohereNano }
        if metal4Available && !parakeetInstalled { return .cohereNano }
        return .parakeet
    }

    static func current(_ defaults: UserDefaults = .standard, paths: CohereModelPaths = .standard,
                        metal4Available: Bool = CohereSTT.metal4Available,
                        parakeetInstalled: Bool = !LocalSTT.usableCandidates(SuperWisprHome.asrModelCandidates, target: LocalSTT.downloadTarget).isEmpty) -> CohereConfig {
        let automatic = CohereUpgrade.usesDefault(defaults, supported: CohereUpgrade.supported)
        return CohereConfig(engine: automatic ? .cohereNano : engine(stored: defaults.string(forKey: ASREngine.defaultsKey),
                                    cohereInstalled: paths.coreMLComplete || (metal4Available && paths.metalComplete),
                                    metal4Available: metal4Available,
                                    parakeetInstalled: parakeetInstalled),
                     mode: defaults.string(forKey: CohereTranscriptMode.defaultsKey).flatMap(CohereTranscriptMode.init(rawValue:)) ?? .clean,
                     languages: LanguageSelection(defaults.string(forKey: CohereLanguage.defaultsKey)))
    }

    /// Die Einstellungen eines Headless-Laufs: `TELL_DEFAULTS_SUITE` (Tests, dieselbe Suite wie die `tell` CLI), sonst die der App
    static func headlessDefaults(environment: [String: String] = ProcessInfo.processInfo.environment) -> UserDefaults {
        environment["TELL_DEFAULTS_SUITE"].flatMap { $0.isEmpty ? nil : UserDefaults(suiteName: $0) } ?? .standard
    }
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
    /// Optionales Core-ML-Encoder-Modell für die Neural Engine. Keine Pflichtdatei im `metalManifest`:
    /// fehlt es, läuft der Metal-Encoder wie bisher auf der GPU.
    var metalHasANEEncoder: Bool {
        FileManager.default.fileExists(atPath: metalDir.appendingPathComponent("encoder.mlmodelc").path)
    }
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
    /// `timestamps`: Wortzeiten ausdrücklich angefordert (Streaming langer Diktate); normale Diktate brauchen nur Text.
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval, timestamps: Bool) async throws -> CohereResult
    var loadedBackend: CohereBackend? { get async }
    var hasWordTimes: Bool { get async }
    func warmUp() async
}

extension CohereRecognizing {
    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval, timestamps: Bool) async throws -> CohereResult {
        _ = timestamps
        return try await recognize(samples, config: config, loadTimeout: loadTimeout)
    }
}

/// Was der Metal-Weg vom Modell braucht; im Test durch eine Attrappe ersetzt
protocol CohereMetalTranscribing: Sendable {
    func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, allowedScripts: [String]?,
                    timestamps: Bool) async throws -> Engine.Transcript
}

extension CohereTranscriber: CohereMetalTranscribing {}

/// Ein absichtlich entladenes Modell ist lokal verfügbar. Ein Ladefehler ist das nicht.
protocol CohereResidency: CohereRecognizing {
    var sleeping: Bool { get async }
    func sleepIfIdle() async -> Bool
    func resumeIfNeeded() async
}

actor CohereSTT: CohereResidency {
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

    /// Bei bereitem Parakeet lädt Cohere nebenläufig. Kein Diktat wartet auf den Modellwechsel.
    static let loadPatience: TimeInterval = 0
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
    private var readinessChanged: (@Sendable () -> Void)?
    func observeReadiness(_ notify: @escaping @Sendable () -> Void) { readinessChanged = notify }

    private var loaded: Loaded? {
        didSet { if oldValue?.backend != loaded?.backend { readinessChanged?() } }
    }
    private var failure: (message: String, at: Date)?
    private(set) var lastError: String? {
        didSet { if loaded == nil && oldValue != lastError { readinessChanged?() } }
    }
    private(set) var loadMs: Double = 0

    init(paths: @escaping @Sendable () -> CohereModelPaths = { .standard }) { self.paths = paths }

    var loadedBackend: CohereBackend? { loaded?.backend }
    var hasWordTimes: Bool { loaded?.wordTimes ?? false }

    private var users = 0
    private(set) var sleeping = false

    func sleepIfIdle() async -> Bool {
        guard !Task.isCancelled, users == 0, loaded != nil else { return false }
        await unload(forIdle: true)
        return true
    }

    func resumeIfNeeded() async {
        guard sleeping else { return }
        do { try await prepare() }
        catch {
            if sleeping { sleeping = false; readinessChanged?() }
        }
    }

    /// Die neue Generation ist vor dem ersten await sichtbar. Ein gleichzeitiger
    /// Tastendruck kann sofort laden und wartet nicht auf die alte GPU.
    func unload(forIdle: Bool = false) async {
        sleeping = forIdle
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
        users += 1
        defer { users -= 1 }
        if let loaded { return loaded.backend }
        if let failure, Date().timeIntervalSince(failure.at) < Self.retryAfter { throw Failure.loadFailed(failure.message) }
        let paths = paths()
        let order = Self.backends(metal: paths.metalComplete, coreML: paths.coreMLComplete, metal4: Self.metal4Available,
                                  forced: Self.forcedBackend)
        guard !order.isEmpty else { throw Failure.noModel }
        let current = gate
        if timeout == 0 {
            Task {
                guard current === gate else { return }
                _ = try? await prepare()
            }
            throw Failure.loading
        }
        do {
            let t0 = Date()
            let result = try await current.load(timeout: timeout) { try await Self.load(order, paths: paths) }
            // währenddessen entladen: das Ergebnis zählt nicht mehr
            guard current === gate else { throw Failure.loading }
            if loaded == nil {
                sleeping = false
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

    /// Nach einem System-Upgrade kann CoreML bereits laufen. Es bleibt bis zum
    /// erfolgreichen Aufwärmen von Metal verfügbar. Eine spätere Abwahl gewinnt.
    func promoteMetalIfAvailable() async {
        users += 1
        defer { users -= 1 }
        let paths = paths()
        guard loaded?.backend == .coreML, Self.metal4Available, paths.metalComplete,
              Self.forcedBackend != .coreML else { return }
        let current = gate
        let candidate = ModelLoadGate<Loaded>()
        let start = Date()
        guard let model = try? await candidate.load(timeout: LocalSTT.loadTimeout, {
            try await Self.load([.metal], paths: paths)
        }), current === gate else { return }
        gate = candidate
        loaded = model
        loadMs = Date().timeIntervalSince(start) * 1000
        lastError = nil
    }

    /// Encoder-Wahl fürs Metal-Paket: ANE nur, wenn `encoder.mlmodelc` optional daneben liegt; sonst GPU.
    nonisolated static func metalEncoder(hasANEEncoder: Bool) -> Engine.EncoderBackend {
        hasANEEncoder ? .neuralEngine : .gpu
    }

    /// Baut den Metal-Transcriber mit bevorzugtem Encoder. Scheitert die optionale ANE-Initialisierung
    /// (z. B. kaputtes/inkompatibles `encoder.mlmodelc`), läuft derselbe Ordner sauber auf der GPU weiter.
    nonisolated static func makeMetalTranscriber<Value>(
        encoder: Engine.EncoderBackend,
        make: (Engine.EncoderBackend) throws -> Value
    ) throws -> Value {
        do { return try make(encoder) } catch {
            guard encoder == .neuralEngine else { throw error }
            NSLog("Tell: Cohere ANE-Encoder nicht nutzbar (%@), Metal-Encoder auf der GPU", error.localizedDescription)
            return try make(.gpu)
        }
    }

    /// Wege der Reihe nach; scheitert Metal (Datei kaputt, GPU), kommt CoreML dran
    private static func load(_ order: [CohereBackend], paths: CohereModelPaths) async throws -> Loaded {
        var last: Error = Failure.noModel
        for backend in order {
            do {
                switch backend {
                case .metal:
                    let encoder = Self.metalEncoder(hasANEEncoder: paths.metalHasANEEncoder)
                    let t = try Self.makeMetalTranscriber(encoder: encoder) { encoder in
                        try CohereTranscriber(folder: paths.metalDir, encoder: encoder)
                    }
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
        try await recognize(samples, config: config, loadTimeout: loadTimeout, timestamps: false)
    }

    func recognize(_ samples: [Float], config: CohereConfig, loadTimeout: TimeInterval, timestamps: Bool) async throws -> CohereResult {
        users += 1
        defer { users -= 1 }
        do { _ = try await prepare(timeout: loadTimeout) }
        catch {
            if sleeping { sleeping = false; readinessChanged?() }
            throw error
        }
        guard let model = loaded else { throw Failure.loading }
        let t0 = Date()
        let seconds = Double(samples.count) / 16_000
        let res = await LocalSTT.withBudget(ms: Self.deadline(audioSeconds: seconds) * 1000) { () async -> Result<CohereResult, Error> in
            do { return .success(try await Self.run(model, samples, config, timestamps: timestamps)) } catch { return .failure(error) }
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

    /// Nur wer Wortzeiten wirklich braucht (Streaming, erzwungene Ausrichtung), zahlt die Ausrichtungsköpfe; ein
    /// normales Kurz-Diktat braucht nur Text und überspringt sie. Japanisch/Chinesisch bleiben ohne Wortzeiten.
    nonisolated static func usesWordTimestamps(requested: Bool, available: Bool, language: CohereLanguage) -> Bool {
        requested && available && language != .ja && language != .zh
    }

    /// Bei mehreren Sprachen läuft das Modell mit `auto`. Dann hält beim Dekodieren nur `allowedScripts` fremde Schriften
    /// heraus. Für Meetings ist das die einzige Prüfung, ihr Text läuft nicht durch `foreignScript`.
    static func run(_ metal: some CohereMetalTranscribing, _ samples: [Float], _ config: CohereConfig, timed: Bool) async throws -> CohereResult {
        let r = try await metal.transcribe(samples, mode: config.mode == .clean ? .clean : .verbatim, language: config.language.rawValue,
                                           allowedScripts: config.languages.scripts, timestamps: timed)
        return CohereResult(text: r.text, ms: 0, backend: .metal,
                            words: r.words.map { CohereWord(text: $0.text, start: $0.start, end: $0.end) })
    }

    private static func run(_ model: Loaded, _ samples: [Float], _ config: CohereConfig, timestamps: Bool) async throws -> CohereResult {
        if let metal = model.metal {
            return try await run(metal, samples, config, timed: usesWordTimestamps(requested: timestamps, available: model.wordTimes,
                                                                                   language: config.language))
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
        users += 1
        defer { users -= 1 }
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

    // MARK: Modell laden (Metal 4 ab macOS 26, CoreML ANE als Rückfall & für macOS 14–25)

    static let metalDownloadSizeMB = 463
    static let downloadSizeMB = 530
    static var preferredDownloadSizeMB: Int { metal4Available ? metalDownloadSizeMB : downloadSizeMB }

    struct MetalModelFile: Sendable, Equatable {
        let name: String
        let bytes: Int64
        let sha256: String
    }

    static let metalDefaultBaseURL = URL(string: "https://downloads.usetell.app/models/cohere-transcribe-2.0-nano-metal-q8q4-v1/")!

    static let metalManifest: [MetalModelFile] = [
        MetalModelFile(name: "index.json", bytes: 93_690,
                       sha256: "de8e0889760a76b8f28f29ce78341ef1bde7f123b2ca338f1ef4935d7de87bb3"),
        MetalModelFile(name: "vocab.json", bytes: 170_589,
                       sha256: "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
        MetalModelFile(name: "alignment.json", bytes: 599_106,
                       sha256: "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
        MetalModelFile(name: "weights.bin", bytes: 484_884_480,
                       sha256: "611d35c61de34ddea2b4671a5b60ee4dd01d93dd563df1a953e6f509bd55629e"),
    ]

    enum DownloadError: Error, LocalizedError {
        case badStatus(String, Int)
        case checksumMismatch(String)
        var errorDescription: String? {
            switch self {
            case .badStatus(let name, let code): return "Download von \(name) fehlgeschlagen (HTTP \(code))"
            case .checksumMismatch(let name): return "Prüfsumme von \(name) stimmt nicht"
            }
        }
    }

    /// SHA-256 einer Datei in 1-MiB-Blöcken (ohne 462 MB in den RAM zu laden).
    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Lädt das Metal-4-Paket (`q8q4`, ~463 MB) atomar in einen Nebenordner, prüft jede Datei per SHA-256
    /// (fail-closed) und benennt erst danach in `cohere-transcribe-2.0-nano-metal` um.
    static func downloadMetalModel(
        paths: CohereModelPaths = .standard,
        baseURL: URL? = nil,
        manifest: [MetalModelFile] = metalManifest,
        fetchFile: (@Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let fm = FileManager.default
        let target = paths.metalDir
        let marker = LocalSTT.downloadMarker(for: target)
        if paths.metalComplete { return }
        let rootURL = baseURL
            ?? ProcessInfo.processInfo.environment["SUPERWISPR_COHERE_METAL_BASE_URL"].flatMap(URL.init(string:))
            ?? metalDefaultBaseURL
        let staging = paths.models.appendingPathComponent("\(CohereModelPaths.metalName).partial", isDirectory: true)
        let meter = ProgressMeter(onProgress)
        let totalBytes = max(1, manifest.reduce(Int64(0)) { $0 + $1.bytes })
        meter.report(0)
        do {
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data().write(to: marker)
            NSLog("Tell: Cohere Metal-4-Modell wird einmalig geladen nach %@", target.path)
            var completedBytes: Int64 = 0
            for item in manifest {
                try Task.checkCancellation()
                let src = rootURL.appendingPathComponent(item.name)
                let dst = staging.appendingPathComponent(item.name)
                let baseCompleted = completedBytes
                try await (fetchFile ?? streamDownloadFile)(src, dst) { received in
                    let frac = Double(min(totalBytes, baseCompleted + received)) / Double(totalBytes)
                    meter.report(min(0.98, frac * 0.98))
                }
                try Task.checkCancellation()
                let actual = try sha256Hex(of: dst)
                guard actual == item.sha256 else { throw DownloadError.checksumMismatch(item.name) }
                completedBytes += item.bytes
                meter.report(min(0.99, Double(completedBytes) / Double(totalBytes) * 0.99))
            }
            let missing = CohereModelPaths.metalRequired.filter { !fm.fileExists(atPath: staging.appendingPathComponent($0).path) }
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

    private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let onBytes: @Sendable (Int64) -> Void
        init(onBytes: @escaping @Sendable (Int64) -> Void) { self.onBytes = onBytes }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                        totalBytesExpectedToWrite: Int64) {
            onBytes(totalBytesWritten)
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    }

    /// Kein Datenfluss bricht nach 30 s ab, die ganze Datei darf 4 Stunden brauchen: `weights.bin` (485 MB) lädt bei
    /// 1 Mbit/s gut eine Stunde.
    static func downloadConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 4 * 60 * 60
        return config
    }

    private static let streamDownloadFile: @Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void = { src, dst, onBytes in
        let delegate = DownloadProgressDelegate(onBytes: onBytes)
        let session = URLSession(configuration: downloadConfiguration(), delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: src)
        req.httpShouldHandleCookies = false
        let (tmpURL, response) = try await session.download(for: req, delegate: delegate)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw DownloadError.badStatus(src.lastPathComponent, status)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.moveItem(at: tmpURL, to: dst)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
    }

    /// Bevorzugter Download für diesen Mac: ab macOS 26 zuerst Metal 4 (~463 MB, 10× schneller), bei Fehler oder
    /// macOS 14–25 automatisch CoreML ANE (~530 MB von Hugging Face). Beim Wechsel beginnt `progress` von vorn.
    static func downloadPreferredModel(
        paths: CohereModelPaths = .standard,
        metal4: Bool = metal4Available,
        fetchFile: (@Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void)? = nil,
        fetch: (@Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void)? = nil,
        progress: ModelDownloadProgress
    ) async throws {
        if metal4 {
            do {
                try await downloadMetalModel(paths: paths, fetchFile: fetchFile, onProgress: { progress.report($0) })
                return
            } catch where !(error is CancellationError) {
                try Task.checkCancellation()
                NSLog("Tell: Cohere Metal-4-Download nicht verfügbar (%@), falle auf CoreML zurück", error.localizedDescription)
                progress.nextModel()
            }
        }
        try await downloadCoreMLModel(paths: paths, fetch: fetch, onProgress: { progress.report($0) })
    }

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

/// Fortschritt eines Downloads, der auf ein Ersatzmodell wechseln kann: je Modell nur vorwärts, das nächste beginnt bei 0.
/// `onChange` meldet jeden neuen Stand, gelesen wird immer der aktuelle (`value`), auch wenn eine Meldung spät ankommt.
final class ModelDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var best: Double?
    private let onChange: @Sendable (ModelDownloadProgress) -> Void

    init(onChange: @escaping @Sendable (ModelDownloadProgress) -> Void = { _ in }) { self.onChange = onChange }

    /// nil = das aktuelle Modell hat noch nichts gemeldet
    var value: Double? { lock.withLock { best } }

    func report(_ value: Double) {
        lock.withLock { best = max(best ?? 0, value) }
        onChange(self)
    }

    func nextModel() {
        lock.withLock { best = nil }
        onChange(self)
    }
}
