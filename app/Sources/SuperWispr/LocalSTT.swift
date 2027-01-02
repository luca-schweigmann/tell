import Accelerate
import CoreML
import FluidAudio
import Foundation
import TellCore

/// Spracherkennung direkt in der App: Parakeet TDT v3 (25 Sprachen) auf der Neural Engine via FluidAudio, auf Wunsch
/// Cohere Transcribe 2.0 Nano (`CohereSTT`). Parakeet bleibt immer der Rückfall.
/// Modelle liegen auf der internen SSD unter `<home>/models/<name>` und werden mit `AsrModels.loadLocal`
/// genau aus diesem Ordner geladen: kein FluidAudio-Cache, keine externe Platte. Nur wenn dort noch gar kein
/// Modell liegt (erster Start auf einem fremden Mac), lädt `loadOrDownload` Parakeet v3 einmalig dorthin.
actor LocalSTT {
    static let shared = LocalSTT()
    @TaskLocal static var streamTimings: DictationTimings?
    private let fallbackCandidates: @Sendable () -> [URL]

    init(fallbackCandidates: @escaping @Sendable () -> [URL] = { SuperWisprHome.asrModelCandidates }) {
        self.fallbackCandidates = fallbackCandidates
    }

    enum STTError: Error, LocalizedError {
        case notReady
        case modelsMissing(String)
        /// Erkennung hing länger als ihre Frist (die Aufnahme bleibt gesichert)
        case timedOut
        /// Modell lud nicht innerhalb von `loadTimeout` (nächster Versuch startet frisch)
        case loadTimedOut
        var errorDescription: String? {
            switch self {
            case .notReady: return "Spracherkennung lädt noch"
            case .timedOut: return "Erkennung hängt. Aufnahme ist gesichert"
            case .loadTimedOut: return "Sprachmodell lädt nicht (Zeitüberschreitung)"
            case .modelsMissing(let p): return "Erkennungsmodell fehlt in \(p)"
            }
        }
    }

    struct Output: Sendable {
        var text: String
        /// Erkennung inklusive Vokabel-Boosting
        var ms: Double
        /// davon Boosting (nil = aus)
        var boostMs: Double?
        var replacements: [String] = []
        /// Boosting übersprungen (zu lang, Zeitbudget, Fehler) -> ungeboosteter Text
        var boostSkipped: String?
        /// verworfene Ersetzungen (kleingeschriebenes Original)
        var boostRejected = 0
        /// Gesamt-Konfidenz und je Token (Start, Ende, Konfidenz), für das Sprach-Gate. nil = die Engine liefert keine
        /// (Cohere, Apple) oder der Text kommt aus dem zweiten Lauf an den Sprechpausen.
        var confidence: Float?
        var tokens: [(start: Double, end: Double, conf: Float?)] = []
        /// Token-Text je Token (Wortanfang = führendes Leerzeichen), parallel zu `tokens`; ohne Boosting-Ersetzungen
        var pieces: [String] = []
        /// `notUnderstood`: gesprochen, aber in einer Schrift, die zu keiner gewählten Sprache passt
        var status = TranscriptionResult.Status.ok
        /// Der zweite Lauf an den Sprechpausen hing über die Frist, `text` ist der erste (nur Diagnose)
        var rerunTimedOut = false
        /// Sprach-Gate oder Schriftprüfung hat zugemacht: Grund + verworfener Text (nur Diagnose)
        var gated: String?
        var gatedText: String?
        /// wer erkannt hat: `parakeet`, `cohere-nano-metal` oder `cohere-nano-coreml`
        var engine = LocalSTT.parakeetName

        /// Das Ergebnis in der gemeinsamen Form (`contract/asr-outcome-v1.json`)
        var result: TranscriptionResult {
            if text.isEmpty, status == .ok { return .init(text: "", status: .notUnderstood, reason: "kein Text") }
            return .init(text: text, confidence: confidence, status: status, reason: gated)
        }

        mutating func reject(_ status: TranscriptionResult.Status, _ reason: String) {
            gatedText = text
            text = ""
            gated = reason
            self.status = status
        }

        /// Fremde Schrift heißt „nicht verstanden“: kein Text, die Aufnahme bleibt. Kein zweiter Versuch.
        func checked(_ languages: LanguageSelection) -> Output {
            let judged = TranscriptionResult.judge(text, languages: languages, speech: { true })
            guard !text.isEmpty, judged.status == .notUnderstood, let reason = judged.reason else { return self }
            var out = self
            out.reject(.notUnderstood, reason)
            return out
        }
    }

    static let parakeetName = "parakeet"

    /// Sprachhinweis für Parakeet aus der gewählten Cohere/App-Sprache statt fest deutsch. `auto` und Sprachen ohne
    /// passenden Parakeet-Skriptfilter bleiben ohne Hinweis (nil).
    nonisolated static func parakeetLanguage(for language: CohereLanguage) -> Language? {
        switch language {
        case .de: return .german
        case .en: return .english
        case .es: return .spanish
        case .fr: return .french
        case .it: return .italian
        case .nl: return .dutch
        case .pl: return .polish
        case .pt: return .portuguese
        case .el: return .greek
        case .auto, .ar, .ja, .ko, .vi, .zh: return nil
        }
    }

    private var readinessChanged: (@Sendable () -> Void)?
    func observeReadiness(_ notify: @escaping @Sendable () -> Void) { readinessChanged = notify }

    private var asr: AsrManager? {
        didSet { if (oldValue == nil) != (asr == nil) { readinessChanged?() } }
    }
    /// Überbrückung: Nach einem Update übersetzt CoreML das Modell neu für die Neural Engine (gemessen 8 bis 24 s). So lange
    /// erkennt dasselbe Modell auf der CPU (lädt in 1,4 bis 2,5 s, sonst 80 ms; Text identisch, 82 statt 39 ms je Satz).
    /// Immer zuerst laden: CoreML übersetzt nur ein Modell zur Zeit, ein zweiter Ladevorgang wartet hinter dem ersten.
    private var bridge: AsrManager? {
        didSet { if (oldValue == nil) != (bridge == nil) { readinessChanged?() } }
    }
    private var parakeet: AsrManager? { asr ?? bridge }

    /// Scheitert auch die CPU, wartet das Diktat wie bisher auf den regulären Ladevorgang.
    private func loadBridge(_ dir: URL) async {
        guard asr == nil, bridge == nil, Self.missingFiles(in: dir).isEmpty else { return }
        let loaded = try? await Task.detached(priority: .userInitiated) {
            let cpu = MLModelConfiguration()
            cpu.computeUnits = .cpuOnly
            let m = AsrManager(config: .default)
            try await m.loadModels(AsrModels.loadLocal(from: dir, version: Self.version(of: dir), configuration: cpu))
            return m
        }.value
        guard asr == nil, let loaded else { return }
        bridge = loaded
    }

    private static func version(of dir: URL) -> AsrModelVersion {
        dir.lastPathComponent.lowercased().contains("ultra") ? .ultra : .v3
    }
    /// Geladenes Modell aus dem Ladetor (abseits des Actors geladen)
    struct Loaded: @unchecked Sendable {
        let asr: AsrManager
        let dir: URL
        let started: Date
    }
    /// Ein CoreML-Laden zur Zeit, mit Frist und Generation (nie zwei parallel, nie ein veralteter Lauf über einem neueren)
    let loadGate = ModelLoadGate<Loaded>()
    private(set) var lastError: String?
    private(set) var modelDir: URL?
    private(set) var loadMs: Double = 0

    struct Readiness: Sendable, Equatable {
        var backend: CohereBackend?
        var parakeet: Bool
        var sleeping = false
    }

    /// Auch ein einzelnes Diktat kann Cohere laden oder nach einer Frist entladen.
    /// Diese Abfrage startet weder eine Erkennung noch einen Download.
    func readiness() async -> Readiness {
        let backend = await cohere.loadedBackend
        let sleeping = await (cohere as? any CohereResidency)?.sleeping == true
        return Readiness(backend: backend, parakeet: parakeet != nil, sleeping: sleeping)
    }

    /// Parakeet geladen, oder Cohere gewählt und geladen
    var isReady: Bool {
        get async {
            if parakeet != nil { return true }
            guard engineConfig().engine == .cohereNano else { return false }
            if await cohere.loadedBackend != nil { return true }
            return await (cohere as? any CohereResidency)?.sleeping == true
        }
    }

    // Actor-Reentranz: auch nach einer äußeren Frist kann der Auftrag noch laufen.
    private var jobs = 0
    private var hasModelWork: Bool { jobs > 0 || provisioning != nil || ctcProvisioning != nil }
    private var lastUse = ContinuousClock.now
    private func endJob() {
        jobs -= 1
        lastUse = .now
    }

    /// Der Aufrufer prüft Aufnahmen, Meetings und wartende Übergaben. Hier
    /// zusätzlich alle Modellnutzer prüfen, auch nach jedem Actor-Wechsel.
    @discardableResult
    func releaseFallbackIfIdle() async -> Bool {
        guard await cohere.loadedBackend != nil, !Task.isCancelled, !hasModelWork,
              engineConfig().engine == .cohereNano, cohereFallback == nil else { return false }
        asr = nil
        bridge = nil
        modelDir = nil
        cachedSession = nil
        ctcLoading = nil
        ctc = nil
        await loadGate.invalidate()
        return true
    }

    static let idleDelay: Duration = .seconds(15 * 60)

    /// Wie lange es bis zum Entladen noch dauert. Der Wecker startet vor dem Ende eines Diktats, gezählt wird ab dessen Ende.
    func idleRemaining(of delay: Duration = LocalSTT.idleDelay) -> Duration {
        max(.zero, delay - lastUse.duration(to: .now))
    }

    func unloadIfIdle(after delay: Duration = LocalSTT.idleDelay) async -> Bool {
        guard !Task.isCancelled, !hasModelWork, lastUse.duration(to: .now) >= delay,
              engineConfig().engine == .cohereNano, let model = cohere as? any CohereResidency else { return false }
        return await model.sleepIfIdle()
    }

    func resumeOnIntent(warm: Bool) async {
        jobs += 1
        defer { endJob() }
        if engineConfig().engine == .cohereNano, let model = cohere as? any CohereResidency, await model.sleeping {
            await model.resumeIfNeeded()
        } else if warm {
            await keepWarm()
        }
    }

    // MARK: Wahl der Erkennung

    /// Woher die Wahl kommt. Standard: Parakeet (Benches, Selftest); App und Probe rufen `useSettings`.
    private var engineConfig: @Sendable () -> CohereConfig = { .parakeet }
    /// Frist der Pipeline je Audiolänge, davon lebt der zweite Lauf an den Sprechpausen
    private var deadline: @Sendable (Double) -> TimeInterval = { DictationPipeline.localDeadline(audioSeconds: $0) }
    private var cohere: any CohereRecognizing = CohereSTT.shared
    /// Warum das letzte Cohere-Diktat bei Parakeet landete (nil = keins)
    private(set) var cohereFallback: String?

    func configure(engine: @escaping @Sendable () -> CohereConfig, cohere recognizer: any CohereRecognizing = CohereSTT.shared,
                   deadline: @escaping @Sendable (Double) -> TimeInterval = { DictationPipeline.localDeadline(audioSeconds: $0) }) {
        engineConfig = engine
        cohere = recognizer
        self.deadline = deadline
    }

    /// App und Headless-Probe: Erkennung nach den Einstellungen (`UserDefaults` ist threadsicher)
    func useSettings(_ defaults: UserDefaults = .standard) {
        nonisolated(unsafe) let d = defaults
        configure(engine: { CohereConfig.current(d) })
    }

    var config: CohereConfig { engineConfig() }

    /// Gewählte Erkennung bereitmachen (Cohere laden bzw. freigeben). nil = Parakeet arbeitet.
    @discardableResult
    func prepareEngine() async -> CohereBackend? {
        jobs += 1
        defer { endJob() }
        let shared = cohere as? CohereSTT
        guard engineConfig().engine == .cohereNano else { await shared?.unload(); return nil }
        do { _ = try await shared?.prepare() } catch { cohereFallback = error.localizedDescription }
        return await cohere.loadedBackend
    }

    /// Darf ein langes Diktat streamen? Parakeet-Boosting braucht
    /// Wortzeiten des ganzen Clips, Cohere überspringt Boosting ohnehin (`boostSkipped = "Cohere"`); Glossar-Aliase
    /// und Begriffe wendet die Pipeline am Ende auf den ganzen Text an. Ein aktives Glossar darf Cohere-Streaming
    /// deshalb nicht abschalten (sonst rechnet ein 20-min-Diktat nach dem Loslassen komplett von vorne).
    nonisolated static func allowsStreaming(boostTerms: [String], engine: ASREngine) -> Bool {
        boostTerms.isEmpty || engine == .cohereNano
    }

    /// Wie `allowsStreaming` mit der aktuell konfigurierten Erkennung (auch für Selftest/Probe).
    func allowsStreaming(boostTerms: [String]) -> Bool {
        Self.allowsStreaming(boostTerms: boostTerms, engine: engineConfig().engine)
    }

    /// Streaming langer Diktate braucht Wortzeiten: Parakeet immer, Cohere nur auf Metal mit `alignment.json`
    var streamingReady: Bool {
        get async {
            if engineConfig().engine == .cohereNano, await cohere.loadedBackend != nil { return await cohere.hasWordTimes }
            return parakeet != nil
        }
    }

    /// Cohere-Durchgang; nil = Parakeet übernimmt (kein Modell, Ladefehler, Frist, Fehler, leer)
    private func cohereOutput(_ samples: [Float], _ config: CohereConfig, timestamps: Bool, fileChunk: Bool) async -> Output? {
        guard !samples.isEmpty else { return nil }
        do {
            let r = try await cohere.recognize(samples, config: config,
                                               loadTimeout: asr == nil ? Self.loadTimeout : CohereSTT.loadPatience,
                                               timestamps: timestamps)
            let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                // Echte Sprache ohne Text: Fehler → Parakeet übernimmt. Reine Stille (z. B. Warmup): ruhig leer zurück.
                if !fileChunk, SpeechGate.pre(samples) == nil { throw CohereSTT.Failure.empty }
                cohereFallback = nil
                var out = Output(text: "", ms: r.ms)
                out.engine = r.backend.statusName
                return out
            }
            var out = Output(text: text, ms: r.ms)
            out.engine = r.backend.statusName
            let timed = CohereSTT.timedPieces(text: text, words: r.words)
            out.pieces = timed.pieces
            out.tokens = timed.times.map { (start: $0.start, end: $0.end, conf: nil) }
            cohereFallback = nil
            return out
        } catch {
            cohereFallback = error.localizedDescription
            NSLog("Tell: %@, Parakeet übernimmt", error.localizedDescription)
            return nil
        }
    }

    /// Pflichtdateien eines Parakeet-v3-Ordners (Ultra hat denselben Vertrag).
    static let requiredFiles = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc",
                                "JointDecisionv3.mlmodelc", "parakeet_vocab.json"]

    static func missingFiles(in dir: URL) -> [String] {
        requiredFiles.filter { !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// Erster vollständiger Kandidat, der wirklich lädt; scheitert Ultra (kaputte Datei, CoreML-Fehler), kommt v3
    /// dran. Lädt keiner, bleibt jede Aufnahme gesichert und wird später erneut umgewandelt.
    func loadPreferred(_ candidates: [URL] = SuperWisprHome.asrModelCandidates) async throws {
        if asr != nil { return }
        var last: Error = STTError.modelsMissing(SuperWisprHome.asrModelDir.path)
        for dir in candidates {
            do { try await load(modelDir: dir); return } catch {
                last = error
                NSLog("SuperWispr: Modell %@ lädt nicht (%@), nächster Kandidat", dir.lastPathComponent, error.localizedDescription)
            }
        }
        throw last
    }

    // MARK: Erster Start: CoreML übersetzt das Modell einmalig für diesen Mac

    /// Merkt, für welches macOS das Modell schon einmal geladen wurde. Fehlt der Stempel oder kam ein macOS-Update,
    /// übersetzt CoreML das Modell neu für die Neural Engine (M1 Pro gemessen ca. 38 s, danach 0,27 s).
    static let preparedStampKey = "asrPreparedStamp"
    static var currentPrepareStamp: String { "parakeet|\(ProcessInfo.processInfo.operatingSystemVersionString)" }
    /// Rein, testbar: true = erster Ladevorgang auf diesem Mac/macOS, also lange Vorbereitung ankündigen
    static func needsFirstPrepare(stored: String?, current: String) -> Bool { stored != current }

    // MARK: Erster Start: Modell einmalig laden

    static let downloadModelName = "parakeet-tdt-0.6b-v3"
    static var downloadTarget: URL { SuperWisprHome.models.appendingPathComponent(downloadModelName, isDirectory: true) }
    /// Liegt neben dem Zielordner, solange ein Download läuft. Ein abgebrochener Download hinterlässt halbe
    /// `.mlmodelc`-Ordner, die wie ein vollständiges Modell aussehen: mit Marker wird weitergeladen statt geladen.
    static func downloadMarker(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).downloading")
    }

    /// Kandidaten ohne den halb geladenen Zielordner.
    static func usableCandidates(_ candidates: [URL], target: URL) -> [URL] {
        guard FileManager.default.fileExists(atPath: downloadMarker(for: target).path) else { return candidates }
        return candidates.filter { $0.standardizedFileURL.path != target.standardizedFileURL.path }
    }

    private var provisioning: Task<Void, Error>?

    /// Vorhandenes Modell sofort laden (ohne jeden Netzzugriff). Nur wenn keins da ist und `allowDownload`:
    /// Parakeet TDT v3 nach `<home>/models` laden (Fortschritt 0…1, steigt nur), dann laden.
    /// Gleichzeitige Aufrufe teilen sich denselben Lauf.
    func loadOrDownload(candidates: [URL] = SuperWisprHome.asrModelCandidates, allowDownload: Bool = true,
                        onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        if asr != nil { return }
        if let provisioning { return try await provisioning.value }
        let target = Self.downloadTarget
        let usable = Self.usableCandidates(candidates, target: target)
        // Modelle da, aber keines lädt: Fehler melden, nie still neu herunterladen
        if !usable.isEmpty { return try await loadPreferred(usable) }
        guard allowDownload else { throw STTError.modelsMissing(SuperWisprHome.asrModelDir.path) }
        let t = Task {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let marker = Self.downloadMarker(for: target)
            try Data().write(to: marker)
            let meter = ProgressMeter(onProgress)
            meter.report(0)
            NSLog("Tell: Sprachmodell wird einmalig geladen nach %@", target.path)
            _ = try await AsrModels.download(to: target, version: .v3, progressHandler: { p in
                // FluidAudio: 0…0,5 Dateien laden, 0,5…1 CoreML kompilieren (je Teilmodell neu)
                if case .compiling = p.phase { meter.report(0.95 + 0.04 * max(0, p.fractionCompleted - 0.5) * 2) }
                else { meter.report(min(0.95, p.fractionCompleted * 2 * 0.95)) }
            })
            try FileManager.default.removeItem(at: marker)
            try await self.load(modelDir: target)
            meter.report(1)
        }
        provisioning = t
        defer { provisioning = nil }
        try await t.value
    }

    /// Höchstens so lange auf das Laden warten (erstes Übersetzen für die Neural Engine gemessen ca. 38 s). Hängt CoreML,
    /// kommt ein Fehler zurück, statt Diktate bis zum Neustart zu sperren; der nächste Versuch lädt frisch.
    static let loadTimeout: TimeInterval = 180

    func load(modelDir dir: URL = SuperWisprHome.asrModelDir) async throws {
        jobs += 1
        defer { endJob() }
        if asr != nil { return }
        await loadBridge(dir)
        do {
            // `AsrModels.loadLocal` blockiert synchron (CoreML übersetzt): läuft im Ladetor abseits dieses Actors,
            // damit die Frist auch dann greift und Diktate nicht bis zum Neustart gesperrt bleiben
            let loaded = try await loadGate.load(timeout: Self.loadTimeout) {
                let missing = Self.missingFiles(in: dir)
                guard missing.isEmpty else { throw STTError.modelsMissing("\(dir.path) (\(missing.joined(separator: ", ")))") }
                let t0 = Date()
                let models = try AsrModels.loadLocal(from: dir, version: Self.version(of: dir))
                let m = AsrManager(config: .default)
                try await m.loadModels(models)
                return Loaded(asr: m, dir: dir, started: t0)
            }
            if asr == nil {
                asr = loaded.asr
                modelDir = loaded.dir
                var state = TdtDecoderState.make(decoderLayers: await loaded.asr.decoderLayerCount)
                _ = try? await loaded.asr.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state,
                                                      language: Self.parakeetLanguage(for: engineConfig().language))  // ANE-Pipeline anwärmen
                bridge = nil
                loadMs = Date().timeIntervalSince(loaded.started) * 1000
            }
            lastError = nil
        } catch ModelLoadGate<Loaded>.Failure.timedOut {
            lastError = STTError.loadTimedOut.localizedDescription
            throw STTError.loadTimedOut
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// 16 kHz mono Float-Samples -> Text + ms. Mit `boostTerms` korrigiert FluidAudios CTC-Wortspotter
    /// (parakeet-ctc-110m, zweiter Encoder) Eigennamen, die Parakeet akustisch belegt falsch geschrieben hat.
    /// `gate`: Sprach-Gate (Standard an). `.postOnly`, wenn der Aufrufer die Pegelprüfung schon gemacht hat.
    enum Gate: Sendable { case off, full, postOnly }

    /// `timestamps`: Wortzeiten ausdrücklich anfordern (Streaming langer Diktate, Meetings). Normale kurze Diktate
    /// brauchen nur Text; Cohere überspringt dann die Word-Alignment-Köpfe.
    ///
    /// Ganze Diktate (mit Sprach-Gate, ohne Wortzeiten) laufen bei zu wenig Text einmal an den Sprechpausen geteilt neu
    /// (`PauseRerun`); danach entscheidet die Schrift. Stücke (Streaming, Meetings) prüft der Aufrufer am ganzen Text,
    /// ebenso Dateien (`fileChunk`): Ein verworfenes Stück mittendrin wäre stiller Verlust.
    func transcribe(samples: [Float], boostTerms: [String] = [], gate: Gate = SpeechGate.enabled ? .full : .off,
                    timestamps: Bool = false, configuration: CohereConfig? = nil, fileChunk: Bool = false) async throws -> Output {
        jobs += 1
        defer { endJob() }
        let started = Date()
        var out = try await recognize(samples: samples, boostTerms: boostTerms, gate: gate, timestamps: timestamps,
                                      configuration: configuration, fileChunk: fileChunk)
        guard gate != .off, !timestamps, out.gated == nil else { return out }
        let languages = (configuration ?? engineConfig()).languages
        let first = out.text
        // Der zweite Lauf darf das Diktat nie kosten: Er bekommt nur, was von der Frist der Pipeline übrig ist.
        let left = 0.8 * deadline(Double(samples.count) / 16_000) - Date().timeIntervalSince(started)
        if left > 0, PauseRerun.isNeeded(text: first, seconds: Double(samples.count) / 16_000, languages: languages) {
            let run = await Self.withBudget(ms: left * 1000) {
                // Die Frist liegt außen: Ein Abbruch hier drin zählte bei Cohere als Fehler und startete Parakeet
                try? await PauseRerun.complete(first, samples: samples, languages: languages, budget: .infinity) { piece in
                    try await self.recognize(samples: piece, boostTerms: boostTerms, gate: .postOnly, timestamps: false,
                                             configuration: configuration, fileChunk: true).text
                }.text
            }
            switch run {
            case .done(let text?) where text != first:
                out.text = text
                // Konfidenz und Wortzeiten gehören zum ersten Text
                out.confidence = nil
                out.tokens = []
                out.pieces = []
                out.replacements = []
            case .done: break
            case .timedOut:
                out.rerunTimedOut = true
                NSLog("Tell: Zweiter Lauf an den Sprechpausen hing über %.1f s, der erste Text gilt", left)
            }
            out.ms = Date().timeIntervalSince(started) * 1000
        }
        return fileChunk ? out : out.checked(languages)
    }

    /// Ein Durchgang der gewählten Engine
    private func recognize(samples: [Float], boostTerms: [String], gate: Gate, timestamps: Bool,
                           configuration: CohereConfig?, fileChunk: Bool) async throws -> Output {
        let config = configuration ?? engineConfig()
        let useCohere = config.engine == .cohereNano
        if !useCohere, parakeet == nil { throw STTError.notReady }
        if gate == .full, let reason = SpeechGate.pre(samples) {
            var o = Output(text: "", ms: 0); o.reject(.silent, reason); o.gatedText = nil; return o
        }
        if useCohere, var out = await cohereOutput(samples, config, timestamps: timestamps, fileChunk: fileChunk) {
            // Vokabel-Boosting rechnet mit Parakeets Wortzeiten, bei Cohere greift nur das Wörterbuch danach
            Self.streamTimings?.noteStreamEngine(out.engine)
            if !boostTerms.isEmpty { out.boostSkipped = "Cohere" }
            return out
        }
        if useCohere, configuration != nil { throw STTError.notReady }
        // Cohere-First-Start: Parakeet erst bei echtem Cohere-Rückfall lokal nachladen (kein Netz, kein verlorenes Diktat)
        // Nach einem Update übersetzt die Neural Engine bis zu 24 s: dann erkennt schon die CPU, der Rest lädt daneben.
        if useCohere, asr == nil {
            let candidates = fallbackCandidates()
            if let dir = Self.usableCandidates(candidates, target: Self.downloadTarget).first { await loadBridge(dir) }
            let load = Task { try? await self.loadOrDownload(candidates: candidates, allowDownload: false) }
            if bridge == nil { _ = await load.value }
        }
        guard let asr = parakeet else { throw STTError.notReady }
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let t = Date()
        let r = try await asr.transcribe(samples, decoderState: &state, language: Self.parakeetLanguage(for: config.language))
        Self.streamTimings?.noteStreamEngine(Self.parakeetName)
        var out = Output(text: r.text, ms: 0)
        out.confidence = r.confidence
        out.tokens = (r.tokenTimings ?? []).map { (start: $0.startTime, end: $0.endTime, conf: $0.confidence) }
        out.pieces = (r.tokenTimings ?? []).map(\.token)
        let audioSeconds = Double(samples.count) / 16_000
        if !boostTerms.isEmpty, audioSeconds <= Self.boostMaxAudioSeconds {
            let tb = Date()
            do {
                if let session = try await boostSession(for: boostTerms) {
                    let timings = r.tokenTimings ?? []
                    let res = await Self.withBudget(ms: Self.boostBudgetMs(audioSeconds: audioSeconds)) {
                        await session.rescore(text: r.text, tokenTimings: timings, audioSamples: samples)
                    }
                    switch res {
                    case .done(let o?) where o.wasModified:
                        let all = o.replacements.filter(\.shouldReplace)
                        let pairs = all.map { (from: $0.originalWord, to: $0.replacementWord ?? "") }
                        let kept = pairs.filter { Self.plausibleReplacement(original: $0.from) }
                        if kept.count == pairs.count {
                            out.text = o.text
                        } else if let t = Self.applyReplacements(kept, to: r.text) {
                            out.text = t
                        }   // sonst: ungeboosteter Text
                        out.replacements = kept.map { "\($0.from) → \($0.to)" }
                        out.boostRejected = pairs.count - kept.count
                    case .timedOut: out.boostSkipped = "Zeitbudget"
                    default: break
                    }
                }
            } catch {
                boostError = error.localizedDescription
                out.boostSkipped = "Fehler"
            }
            out.boostMs = Date().timeIntervalSince(tb) * 1000
        } else if !boostTerms.isEmpty {
            out.boostSkipped = "zu lang"
        }
        out.text = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if gate != .off, let reason = Self.postGate(out) {
            out.reject(.silent, reason)
        }
        out.ms = Date().timeIntervalSince(t) * 1000
        return out
    }

    /// Nachprüfung des Sprach-Gates über Parakeets Konfidenz. Cohere liefert keine: dort zählt nur die Pegelprüfung.
    static func postGate(_ out: Output) -> String? {
        guard out.engine == parakeetName, let confidence = out.confidence else { return nil }
        return SpeechGate.post(text: out.text, confidence: confidence)
    }

    // MARK: Vokabel-Boosting

    /// Deutsch: Eigennamen, die Parakeet verhört, kommen groß oder als Kompositum an („Magic Line-Zahlen“,
    /// „Superbase-Migration“). Kleingeschriebene Wörter sind Verben/Funktionswörter („oder → Codex“,
    /// „glaube → Claude“ auf 10 min Fremdtext) -> nie ersetzen.
    static func plausibleReplacement(original: String) -> Bool {
        guard let c = original.first(where: \.isLetter) else { return false }
        return c.isUppercase
    }

    /// Nur die erlaubten Ersetzungen in Zeitreihenfolge anwenden; Satzzeichen am Ende bleiben stehen.
    /// nil = eine Stelle nicht gefunden (dann lieber ungeboosteter Text).
    static func applyReplacements(_ pairs: [(from: String, to: String)], to text: String) -> String? {
        var result = ""
        var rest = text[...]
        for p in pairs {
            guard !p.from.isEmpty, let r = rest.range(of: p.from) else { return nil }
            let trailing = String(p.from.reversed().prefix(while: { ".,;:!?".contains($0) }).reversed())
            let to = p.to.hasSuffix(trailing) ? p.to : p.to + trailing
            result += rest[..<r.lowerBound] + to
            rest = rest[r.upperBound...]
        }
        return result + rest
    }

    private var ctc: CtcModels?
    private var ctcLoading: Task<CtcModels, Error>?
    private var cachedSession: (key: String, session: VocabularyBoostingSession)?
    private(set) var boostError: String?

    static let ctcRequired = ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "vocab.json", "tokenizer.json"]

    private func ctcModels() async throws -> CtcModels {
        if let ctc { return ctc }
        if let ctcLoading { return try await ctcLoading.value }
        let dir = SuperWisprHome.ctcModelDir
        let t = Task { () throws -> CtcModels in
            let missing = Self.ctcRequired.filter { !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
            guard missing.isEmpty else { throw STTError.modelsMissing("\(dir.path) (\(missing.joined(separator: ", ")))") }
            return try await CtcModels.loadDirect(from: dir, variant: .ctc110m)
        }
        ctcLoading = t
        defer { ctcLoading = nil }
        let m = try await t.value
        ctc = m
        boostError = nil
        return m
    }

    /// Diktat-Profil: die akustische „Rettung“ (ersetzt Wörter ohne Schreibähnlichkeit, z. B. „kannst“ → „Edge Functions“)
    /// ist aus. Zum Messen per Umgebung umstellbar: SUPERWISPR_BOOST_RESCUE=1, SUPERWISPR_BOOST_CBW, SUPERWISPR_BOOST_MINSIM.
    static var boostConfig: VocabularyRescorer.Config {
        VocabularyRescorer.Config(spotterRescueEnabled: ProcessInfo.processInfo.environment["SUPERWISPR_BOOST_RESCUE"] == "1")
    }
    static var boostThresholds: VocabularyBoostingSession.Thresholds {
        let env = ProcessInfo.processInfo.environment
        return .init(cbw: env["SUPERWISPR_BOOST_CBW"].flatMap(Float.init),
                     minSimilarity: env["SUPERWISPR_BOOST_MINSIM"].flatMap(Float.init))
    }
    static var boostProfile: String {
        let t = boostThresholds
        return "rescue \(boostConfig.spotterRescueEnabled ? "an" : "aus"), cbw \(t.cbw.map { "\($0)" } ?? "std"), minSim \(t.minSimilarity.map { "\($0)" } ?? "std")"
    }

    /// Boosting darf nie ein Diktat kosten: über `boostMaxAudioSeconds` aus, sonst Frist; danach ungeboosteter Text.
    /// Messung (M4 Max, s. README): Rescoring wächst linear mit der Länge.
    static var boostMaxAudioSeconds: Double {
        ProcessInfo.processInfo.environment["SUPERWISPR_BOOST_MAX_S"].flatMap(Double.init) ?? 120
    }
    static func boostBudgetMs(audioSeconds: Double) -> Double {
        if let v = ProcessInfo.processInfo.environment["SUPERWISPR_BOOST_BUDGET_MS"].flatMap(Double.init) { return v }
        return 400 + 15 * audioSeconds
    }

    enum Budget<T: Sendable>: Sendable { case done(T), timedOut }

    /// Führt `work` aus, gibt aber spätestens nach `ms` zurück (die Arbeit läuft dann im Hintergrund zu Ende).
    static func withBudget<T: Sendable>(ms: Double, _ work: @escaping @Sendable () async -> T) async -> Budget<T> {
        if ms <= 0 { return .done(await work()) }
        let once = OnceFlag()
        return await withCheckedContinuation { (c: CheckedContinuation<Budget<T>, Never>) in
            Task.detached(priority: .userInitiated) {
                let v = await work()
                if once.claim() { c.resume(returning: .done(v)) }
            }
            Task.detached {
                try? await Task.sleep(for: .milliseconds(Int(ms)))
                if once.claim() { c.resume(returning: .timedOut) }
            }
        }
    }

    /// Begriffe bereinigen: doppelte raus, mindestens 3 Zeichen (FluidAudio ignoriert kürzere ohnehin).
    static func normalizedTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 3 && seen.insert($0.lowercased()).inserted }
            .sorted()
    }

    /// Sitzung je Begriffsliste; beim Tastendruck vorbereitet, damit das Loslassen nur noch rescort.
    private func boostSession(for terms: [String]) async throws -> VocabularyBoostingSession? {
        let clean = Self.normalizedTerms(terms)
        guard !clean.isEmpty else { return nil }
        let key = clean.joined(separator: "\u{1F}")
        if let c = cachedSession, c.key == key { return c.session }
        let models = try await ctcModels()
        let vocab = CustomVocabularyContext(terms: clean.map { CustomVocabularyTerm(text: $0) })
        let s = try await VocabularyBoostingSession(vocabulary: vocab, ctcModels: models,
                                                    config: Self.boostConfig, thresholds: Self.boostThresholds)
        cachedSession = (key, s)
        return s
    }

    /// Beim Tastendruck: CTC-Modell und Sitzung schon bauen, während gesprochen wird.
    func prepareBoost(terms: [String]) async {
        jobs += 1
        defer { endJob() }
        if engineConfig().engine == .cohereNano, await cohere.loadedBackend != nil { return }
        do { _ = try await boostSession(for: terms) } catch { boostError = error.localizedDescription }
    }

    /// CTC-Modell (Vokabel-Boosting) ist geladen
    var ctcLoaded: Bool { ctc != nil }

    /// Alle CTC-Pflichtdateien liegen in `<home>/models/parakeet-ctc-110m-coreml` (ohne zu laden, ohne Netz)
    nonisolated static func ctcModelAvailable(at dir: URL = SuperWisprHome.ctcModelDir) -> Bool {
        ctcRequired.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }
    nonisolated var ctcModelAvailable: Bool { Self.ctcModelAvailable() }

    private var ctcProvisioning: Task<Bool, Never>?
    /// letzter Download-Fehler des CTC-Modells (nil = keiner)
    private(set) var ctcDownloadError: String?

    /// Vokabel-Boosting: CTC-Modell (parakeet-ctc-110m, ~100 MB) einmalig nach `<home>/models` laden.
    /// true = Modell liegt bereit (schon da oder geladen). Offline oder Fehler: false, sauber geloggt, die Erkennung
    /// läuft ohne Boosting weiter (TDT allein). Gleichzeitige Aufrufe teilen sich einen Lauf.
    @discardableResult
    func ensureCtcModel(onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> Bool {
        if Self.ctcModelAvailable() { return true }
        if let ctcProvisioning { return await ctcProvisioning.value }
        let target = SuperWisprHome.ctcModelDir
        let t = Task { () -> Bool in
            let meter = ProgressMeter(onProgress)
            meter.report(0)
            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                NSLog("Tell: CTC-Modell wird einmalig geladen nach %@", target.path)
                _ = try await CtcModels.download(to: target, variant: .ctc110m, progressHandler: { p in meter.report(p.fractionCompleted) })
                guard Self.ctcModelAvailable(at: target) else {
                    throw STTError.modelsMissing("\(target.path) (unvollständig nach dem Download)")
                }
                meter.report(1)
                return true
            } catch {
                NSLog("Tell: CTC-Modell nicht geladen (%@), Erkennung läuft ohne Boosting", error.localizedDescription)
                self.setCtcDownloadError(error.localizedDescription)
                return false
            }
        }
        ctcProvisioning = t
        defer { ctcProvisioning = nil }
        let ok = await t.value
        if ok { ctcDownloadError = nil; ctcLoading = nil }
        return ok
    }

    private func setCtcDownloadError(_ e: String) { ctcDownloadError = e }

    /// Hält die aktive Erkennungs-Pipeline warm (alle paar Minuten 0,5 s Stille). Läuft Cohere, weckt Tell Parakeet nicht mit auf.
    func keepWarm() async {
        jobs += 1
        defer { endJob() }
        if engineConfig().engine == .cohereNano {
            await cohere.warmUp()
            if await cohere.loadedBackend != nil { return }
        }
        guard let asr else { return }
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        _ = try? await asr.transcribe([Float](repeating: 0, count: 8_000), decoderState: &state,
                                      language: Self.parakeetLanguage(for: engineConfig().language))
    }

    /// SIMD-Umrechnung Int16 → Float32 via Accelerate (bitidentisch zu `Float($0) / 32768`, da 32768 = 2^15 exakt).
    static func floats(_ pcm: [Int16]) -> [Float] {
        guard !pcm.isEmpty else { return [] }
        var out = [Float](repeating: 0, count: pcm.count)
        var scale: Float = 1.0 / 32768.0
        pcm.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                vDSP_vflt16(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(pcm.count))
                vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(pcm.count))
            }
        }
        return out
    }

    /// Eine Zeile für Logs und Beweise: woher das Modell kam.
    func describe() -> String {
        guard let d = modelDir else { return "nicht geladen" }
        return "\(d.resolvingSymlinksInPath().path) (intern: \(SuperWisprHome.isInternal(d) ? "ja" : "nein"), geladen in \(Int(loadMs)) ms)"
    }
}

/// Fortschritt nur vorwärts, in 0…1 und in Schritten ab 0,5 % (FluidAudio meldet tausendfach), egal in welcher
/// Reihenfolge die Meldungen kommen. 100 % kommt immer an.
final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var best = -1.0
    private let sink: (@Sendable (Double) -> Void)?
    init(_ sink: (@Sendable (Double) -> Void)?) { self.sink = sink }
    func report(_ value: Double) {
        let next: Double? = lock.withLock {
            let v = max(0, min(1, value))
            guard v > best, v - best >= 0.005 || v == 1 else { return nil }
            best = v
            return v
        }
        if let next { sink?(next) }
    }
}

/// Genau einer gewinnt (für Fristen ohne kooperatives Abbrechen).
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func claim() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
}
