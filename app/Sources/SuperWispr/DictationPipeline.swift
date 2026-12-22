import Foundation
import TellCore

/// Dauern ab Loslassen. WAV und Erkennung überlappen sich. Die vorhandenen
/// PhaseClock-Marken bleiben absolute Abstände zum Tastenevent.
final class DictationTimings: @unchecked Sendable {
    enum Phase: String, CodingKey, CaseIterable, Sendable { case wav_ms, spec_ms, post_ms, persist_ms, paste_ms }
    private let lock = NSLock()
    private var durations: [Phase: Int] = [:]
    private var streamEngines = Set<String>()

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func finish(_ phase: Phase, since start: TimeInterval) {
        let ms = Int(((Self.now - start) * 1000).rounded())
        lock.withLock { durations[phase] = ms }
    }

    func noteStreamEngine(_ engine: String) {
        lock.withLock { _ = streamEngines.insert(engine) }
    }

    private struct Event: Encodable {
        let trace: LatencyLog.Trace
        let times: [Phase: Int]
        let appShot: Bool

        enum Flag: String, CodingKey { case app_shot }
        func encode(to encoder: Encoder) throws {
            try trace.encode(to: encoder)
            var flags = encoder.container(keyedBy: Flag.self)
            try flags.encode(appShot, forKey: .app_shot)
            var phases = encoder.container(keyedBy: Phase.self)
            for phase in Phase.allCases { try phases.encode(times[phase] ?? 0, forKey: phase) }
        }
    }

    /// Beide Wege schreiben dasselbe flache JSONL-Schema, ohne Gerätenamen oder freie Textfelder.
    func line(_ base: LatencyLog.Trace, engine: String?, appShot: Bool) -> String? {
        var trace = base
        trace.mic = nil
        let (times, engines) = lock.withLock { (durations, streamEngines) }
        let source = engine ?? (engines.count == 1 ? engines.first : nil)
        switch source {
        case LocalSTT.parakeetName, CohereBackend.metal.statusName, CohereBackend.coreML.statusName:
            trace.stt = source ?? "unknown"
        default: trace.stt = engines.count > 1 ? "mixed" : "unknown"
        }
        // Die Modellzeit eines Vorab-Treffers liegt vor Key-Up. Ab hier zählt
        // nur das Abholen (spec_ms), beim Streaming der noch offene Rest.
        if trace.spec_hit == true { trace.stt_ms = 0 }
        else if !trace.streaming, let start = trace.stt_start_ms, let end = trace.stt_done_ms {
            trace.stt_ms = max(0, end - start)
        }
        let event = Event(trace: trace, times: times, appShot: appShot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(event) else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }
}

/// Alles, was beim Tastendruck über das Diktat feststeht.
struct DictationRequest: Sendable {
    var mode: Mode
    var app: String?
    var ctx: DictationContext
    var terms: [String]
    var rawMode: Bool
    var rewrite: Bool
    var boostTerms: [String]
    var sendEnter: Bool
    /// gesicherte WAV dieser Aufnahme (bleibt bei jedem Fehler liegen)
    var recording: URL? = nil
    /// „Energie & Dehnung“: gehaltene Ausrufe aus der Stimme übernehmen (nie im Modus `.code`)
    var expressiveVoice: Bool = false
    /// Inkognito: kein Verlauf, Aufnahme wird gelöscht, kein Auto-Lernen, Einfügen ohne Zwischenablage-Spur
    var incognito: Bool = false
    /// Phasen-Zeitpunkte ab Loslassen (nil = nicht messen)
    var clock: PhaseClock? = nil
    var timings: DictationTimings? = nil
    /// App vorne beim Loslassen (nil = unbekannt). Wechsel danach = Diktat wird gerettet statt am falschen Ziel eingefügt.
    var appAtKeyUp: String? = nil
    /// „Erneut umwandeln“ auf einer geretteten Aufnahme: die Datei bleibt in jedem Ausgang liegen, auch wenn gerade
    /// Inkognito, ein Passwortfeld oder eine ausgeschlossene App aktiv ist (sie ist vielleicht die einzige Kopie).
    var keepRecording: Bool = false
    /// Voice-Edit: beim Lesen gebundenes Ziel (App/PID, Feld, Auswahlbereich, Ausgangstext).
    var voiceEditTarget: VoiceEditTarget? = nil
    /// Auch ohne erfolgreich gebundenes Ziel muss der Voice-Edit fail-closed prüfen (keine Auswahl überschreiben).
    var requiresVoiceEditTarget: Bool = false
}

/// Warum ein Diktat keine Spur hinterlässt (kein Verlauf, keine WAV, kein Lernen)
enum PrivacyReason: String, Sendable { case incognito, excludedApp, secure }

/// Erkennung läuft immer auf der Neural Engine in der App (kein Daemon-Rückfall mehr)
enum STTRoute: String, Sendable { case neuralEngine = "ane" }

struct DictationOutcome: Sendable {
    enum Kind: Sendable, Equatable {
        case pasted(PasteResult)
        case routed(DeliveryAction)
        /// Passwort-/Secure-Feld: nie eingefügt, Text liegt im Speicher
        case secureKept
        case nothingRecognized
        /// Umschreiben der Auswahl ging nicht (kein Apple Intelligence, Schutzregel, Frist): Auswahl bleibt unverändert
        case rewriteUnavailable
        /// keine Erkennung erreichbar: Aufnahme bleibt gesichert
        case sttFailed(String)
        /// Im Rettungs-Puffer. Bei unklarer Übergabe nur Kopieren anbieten.
        case rescued(RescueReason)
        /// „Speicher das als Snippet …“ bei markiertem Text: Snippet angelegt, Auswahl unverändert
        case snippetSaved(trigger: String, id: String)
        case snippetInvalid(String)
    }
    var kind: Kind
    var text: String = ""
    var id: Int?
    /// Nur bei einem eindeutig zugeordneten Modell. Streaming kann mehrere Durchgänge verwenden.
    var recognitionEngine: String?
    var sttMs: Double = 0
    var route: STTRoute = .neuralEngine
    var sent = false
    /// Nutzer hat während des Sprechens in eine andere App gewechselt (dorthin eingefügt)
    var appSwitched = false
    /// Politur-Dauer und eingerastete Begriffe (für die lokalen Traces)
    var polishMs: Double?
    var snapped: Int?
    /// gesetzt = nichts gespeichert, Aufnahme gelöscht, kein Auto-Lernen
    var privacy: PrivacyReason?
    /// Eine gesicherte WAV liegt nach dem Diktat noch auf der Platte (nur dann darf das HUD „gesichert“ sagen)
    var recordingKept = true
    /// lokale Politur: welche Stufe lief (nil = ohne `LocalPolisher`, nur `LocalPostprocess`)
    var polishTier: LocalPolisher.Tier?
    /// Stufe 1 verworfen (Schutzregel, Frist, Fehler) oder lokales Umschreiben abgelehnt
    var guardFallbackReason: String?
    /// Kontext-Chamäleon: gewählte Form und – wenn sie etwas geändert hat – derselbe Text ohne Form (für `Original`)
    var form: StyleProfile = .standard
    var formOriginal: String?
    /// Voice-Snippets: ersetzte Auslöser und der Text mit den gesprochenen Wörtern (für `Wörtlich`)
    var snippetHits: [SnippetEngine.Hit] = []
    var literal: String?
    /// App, in die eingefügt wurde (Rücknahme nur dort)
    var insertedApp: String?
    /// Positiver Beleg für die exakte Einfügestelle (Prozess, Feld, Textbereich/Text) für `Original`/`Wörtlich`
    var insertionProof: InsertionProof?
}

extension DictationOutcome {
    /// Was das HUD am Ende sagt (nil = Erfolgsanzeige mit Latenz)
    var hudMessage: String? {
        switch kind {
        case .routed(let action): return action == .localCommand ? "Programm gestartet" : "An Webhook übergeben"
        case .nothingRecognized:
            return privacy == nil && recordingKept ? "Nichts erkannt, Aufnahme im Menü gesichert" : "Nichts erkannt"
        case .rewriteUnavailable:
            return guardFallbackReason == nil ? "Umschreiben braucht Apple Intelligence, Auswahl unverändert"
                : "Umschreiben nicht sicher, Auswahl unverändert"
        case .sttFailed:
            if recordingKept { return "Aufnahme gesichert, im Menü erneut umwandeln" }
            return privacy == nil ? "Nicht erkannt, Aufnahme ließ sich nicht sichern" : "Nicht erkannt, privat, keine Aufnahme gespeichert"
        case .secureKept: return "Passwortfeld: in Zwischenablage kopiert"
        case .rescued, .snippetSaved, .pasted(.clipboardChanged), .pasted(.notDelivered), .pasted(.privateCopyRequired), .pasted(.sentUnconfirmed): return nil
        case .snippetInvalid(let why): return "Snippet nicht gespeichert. \(why)"
        case .pasted(.clipboardOnly): return "In der Zwischenablage, mit ⌘V einfügen"
        case .pasted(.pasted):
            return nil
        }
    }
}

/// Der eine Weg vom Audio zum eingefügten Text, komplett in diesem Prozess (Swift 6, kein Daemon, kein IPC):
/// Erkennung (Neural Engine) → Rewrite der Auswahl (Apple Intelligence) oder Nachbearbeitung (`LocalPolisher` /
/// `LocalPostprocess`: Aliase, Zögerlaute, Schleifen, Kontext-Disambiguierung, Begriffe) → Satzanpassung an den Cursor
/// → Einfügen → optional Enter.
@MainActor
struct DictationPipeline {
    typealias LocalTranscribe = @Sendable ([Int16], [String]) async throws -> LocalSTT.Output

    /// Glossar für die Nachbearbeitung ohne `polisher`
    var glossary: (terms: [String], aliases: [String: String]) = ([], [:])
    /// Native Politur (Stufe 0/1) und Umschreiben mit Apple Intelligence. nil = nur `LocalPostprocess` mit `glossary`.
    var polisher: LocalPolisher?
    /// Verlauf (`history.db`): jedes nicht private Diktat bekommt eine ID (Auto-Lernen, „Korrektur melden“). nil = kein Verlauf
    var history: DictationHistory?
    /// Bundle-IDs, in denen jedes Diktat privat läuft (vorne beim Start oder beim Einfügen)
    var excludedApps: [String] = []
    /// Einfügen für private Diktate (Direct AX, sonst Transient + Concealed + Wiederherstellen). nil = `paste`.
    var pastePrivately: (@MainActor (String) async -> PasteResult)?
    /// Passwortfeld in einem privaten Diktat: in die Zwischenablage ohne Verlaufs-Eintrag. nil = `copyOnly`.
    var copyPrivately: (@MainActor (String) -> Void)?
    /// nil = Neural-Engine-Erkennung nicht geladen
    var local: LocalTranscribe?
    var dictationProfile: DictationProfile?
    var deviceOnly = false
    var profileDelivery: (@MainActor (String, Int?) -> Bool)?
    /// Wartet (höchstens `timeout` s) darauf, dass die Neural Engine lädt; nil = kam nicht
    var waitForLocal: @Sendable (TimeInterval) async -> LocalTranscribe? = { _ in nil }
    var paste: @MainActor (String) async -> PasteResult
    /// Ergebnis der Erkennung mit Token-Zeiten, vor dem Einfügen (App-Shot-Verweise)
    var onRecognized: (@MainActor (LocalSTT.Output) -> Void)?
    var sendReturn: @MainActor () -> Void
    var returnTarget: ReturnTarget?
    /// Nur bei überlappenden Aufnahmen mit freigegebenem Kontext.
    var followsPending = false
    /// Erst bei einer weiteren Aufnahme zusätzlich das alte Ziel und eine neue Markierung prüfen.
    var originalFieldFocused: (@MainActor () -> Bool)?
    /// Sobald die nächste Aufnahme begonnen hat, gehört Return nicht mehr zum alten Diktat.
    var stillCurrent: @MainActor () -> Bool = { true }
    /// Serielle Übergabe: nur Cursor-Anpassung + Ziel-Paste warten auf den Vorgänger; alles davor/danach läuft parallel.
    var waitForPasteTurn: @MainActor () async -> Void = {}
    var finishPasteTurn: @MainActor () -> Void = {}
    /// Zwischenstand für das HUD („Erkennung lädt … Aufnahme ist gesichert“)
    var onStatus: @MainActor (String) -> Void = { _ in }
    /// Textspeicher, wird vor dem Einfügen geschrieben
    var store: DictationStore? = nil
    var tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
    var localWait: TimeInterval = 60
    /// Frist für die Neural Engine je Audio-Sekunde (gemessen schlimmster Fall RTFx 12: 76 s in 6,3 s)
    var localBudget: @Sendable (Double) -> TimeInterval = { DictationPipeline.localDeadline(audioSeconds: $0) }
    /// Direkt vor dem Einfügen: welche App ist vorne (nil = unbekannt), Passwortfeld/Secure Input aktiv?
    var frontApp: @MainActor () -> String? = { nil }
    var secureNow: @MainActor () -> Bool = { false }
    /// Nur in die Zwischenablage (wenn das Ziel nicht mehr stimmt)
    var copyOnly: @MainActor (String) -> Void = { _ in }
    /// Die WAV wird parallel zur Erkennung abgeschlossen (Hebel 5). Erst nach dem Einfügen (bzw. im Fehlerpfad vor
    /// `recordingIntact`) wird hierauf gewartet; wer die Datei anfasst (Löschen bei privaten Diktaten), wartet vorher.
    var recordingFinalized: @Sendable () async -> Void = {}
    /// Finaler Pfad der Aufnahme nach `recordingFinalized` (z. B. in den Geräteschutz verschoben). Standard unverändert.
    var recordingResolvedURL: @Sendable (URL) async -> URL? = { $0 }
    /// Liegt die Aufnahme vollständig auf der Platte? Standard: die Datei existiert (Erneut umwandeln). Frische Diktate
    /// fragen den Spool (`RecordingSpool.finish()`): bei Platte voll ist die Datei kürzer als das Diktat.
    var recordingIntact: @Sendable (URL) async -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    /// Rettungs-Puffer: Text, privat?, Grund. Nie die System-Zwischenablage.
    var rescue: @MainActor (String, Bool, RescueReason) -> Void = { _, _, _ in }
    /// Voice-Snippets (aktive) und Platzhalter-Füller (`{datum}`, `{zwischenablage}` …)
    var snippets: [Snippet] = []
    var fillPlaceholders: @MainActor (String) -> String = { $0 }
    /// Snippet per Stimme anlegen (Auslöser, Text). nil = abgeschaltet
    var saveSnippet: (@MainActor (String, String) -> SnippetStore.AddResult)?

    nonisolated static func localDeadline(audioSeconds s: Double) -> TimeInterval { 20 + 0.25 * s }

    /// InsertionProof (AX-Feld lesen) nur, wenn danach wirklich Rücknahme/Wörtlich/Original oder die Markierung
    /// nach dem Voice-Edit angeboten wird; normale Diktate sparen den extra AX-Rundgang.
    nonisolated static func needsInsertionProof(rewrite: Bool, form: StyleProfile, formOriginal: String?,
                                                snippetHits: Int, hasLiteral: Bool) -> Bool {
        rewrite || (snippetHits > 0 && hasLiteral) || (formOriginal != nil && form != .standard && form != .code)
    }

    /// `recordingIntact` für ein frisches Diktat: gesichert nur, wenn der Spool vollständig auf die Platte kam und die
    /// Datei genau diese ist (oder während „Nur auf diesem Gerät“ mit gleichem Dateinamen in den Geräteschutz verschoben wurde).
    nonisolated static func spoolIntact(_ finalizing: Task<RecordingSpool.Finalized, Never>) -> @Sendable (URL) async -> Bool {
        { url in
            let f = await finalizing.value
            let movedProtected: Bool = {
                guard let src = f.url, DeviceHistory.protected(url), src.pathExtension == url.pathExtension else { return false }
                let srcStem = src.deletingPathExtension().lastPathComponent
                let dstStem = url.deletingPathExtension().lastPathComponent
                return dstStem == srcStem || dstStem.hasPrefix(srcStem + "-")
            }()
            let sameFile = f.url?.standardizedFileURL == url.standardizedFileURL || movedProtected
            return f.complete && sameFile && FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// Sprach-Gate: Aufnahme ohne Sprache (Stille, Rauschen, Klick) -> „Nichts erkannt“, kein Modell
    var speechGate = SpeechGate.enabled

    /// Volle Erkennung der Neural Engine mit Wortzeiten. Lädt das Modell noch, wird bis `localWait` gewartet; hängt es
    /// über die Frist oder wirft es, kommt der Fehler zurück und die Aufnahme bleibt gesichert (nie ein zweiter Prozess).
    typealias Recognition = (text: String, ms: Double, route: STTRoute, output: LocalSTT.Output?)
    private(set) var prepared: (clock: PhaseClock, task: Task<Recognition, Error>)?

    /// Nach dem Konverter-Drain ist das PCM vollständig. Nur der lokale Lauf
    /// darf die WAV überholen, auch ein Fehler wird genau einmal verarbeitet.
    /// Bei App-Shots können die Bilder währenddessen fertig werden.
    mutating func preRecognize(_ samples: [Int16], terms: [String], clock: PhaseClock) {
        guard local != nil else { return }
        let pipeline = self
        let task = Task {
            clock.mark(.sttStart)
            defer { clock.mark(.sttDone) }
            return try await pipeline.recognize(samples, terms: terms)
        }
        prepared = (clock, task)
    }

    private func recognize(_ samples: [Int16], terms: [String]) async throws -> Recognition {
        if speechGate, SpeechGate.pre(samples) != nil { return ("", 0, .neuralEngine, nil) }
        var local = self.local
        if local == nil {
            onStatus("Erkennung lädt … Aufnahme ist gesichert")
            local = await waitForLocal(localWait)
        }
        guard let local else { throw LocalSTT.STTError.notReady }
        let output = try await Self.recognizeLocal(samples, terms: terms, budget: localBudget, local: local)
        return (output.text, output.ms, .neuralEngine, output)
    }

    /// Gemeinsame lokale Erkennung für Diktat und Sprachprobe. Kein Fokus, Verlauf oder Einfügen.
    static func recognizeLocal(_ samples: [Int16], terms: [String], budget localBudget: @Sendable (Double) -> TimeInterval,
                               local: @escaping LocalTranscribe) async throws -> LocalSTT.Output {
        let seconds = Double(samples.count) / 16_000
        let res = await LocalSTT.withBudget(ms: localBudget(seconds) * 1000) { () async -> Result<LocalSTT.Output, Error> in
            do { return .success(try await local(samples, terms)) } catch { return .failure(error) }
        }
        switch res {
        case .done(.success(let o)): return o
        case .done(.failure(let e)): throw e
        case .timedOut: throw LocalSTT.STTError.timedOut
        }
    }

    /// Privat schon beim Start: Inkognito, ausgeschlossene App oder Passwortfeld
    func privacy(for req: DictationRequest) -> PrivacyReason? {
        if req.incognito { return .incognito }
        if Settings.isExcluded(req.app, in: excludedApps) { return .excludedApp }
        if req.ctx.secure { return .secure }
        return nil
    }

    /// `recognized`: Text schon beim Sprechen erkannt (Streaming, Neural Engine) -> keine zweite Erkennung.
    /// `speculated`: voller Einzeldurchgang schon vor dem Loslassen (Vor-Erkennung am Sprechende, mit Wortzeiten).
    /// Leer oder nil -> volle Erkennung auf `samples`.
    /// Private Diktate (`privacy`): kein Eintrag im Textspeicher, die gesicherte WAV wird in jedem Ausgang gelöscht.
    func run(samples: [Int16], _ req: DictationRequest, recognized: (text: String, ms: Double)? = nil,
             speculated: LocalSTT.Output? = nil) async -> DictationOutcome {
        var out = await process(samples: samples, req, recognized: recognized, speculated: speculated)
        if out.privacy == nil { out.privacy = self.privacy(for: req) }
        if out.privacy != nil { out.recognitionEngine = nil }
        if out.privacy != nil, !req.keepRecording, let rec = req.recording {
            await recordingFinalized()
            let final = await recordingResolvedURL(rec) ?? rec
            try? FileManager.default.removeItem(at: final)
        }
        // „gesichert“ nur mit vollständiger, vorhandener Datei (Platte voll oder Datei fehlt: das HUD lügt nicht)
        if let rec = req.recording, out.privacy == nil || req.keepRecording {
            await recordingFinalized()
            let final = await recordingResolvedURL(rec) ?? rec
            out.recordingKept = await recordingIntact(final)
        } else {
            out.recordingKept = false
        }
        return out
    }

    private func process(samples: [Int16], _ req: DictationRequest, recognized: (text: String, ms: Double)?,
                         speculated: LocalSTT.Output?) async -> DictationOutcome {
        var turnFinished = false
        func endTurn() {
            guard !turnFinished else { return }
            turnFinished = true
            finishPasteTurn()
        }
        defer { endTurn() }
        var stt: Recognition
        if prepared?.clock !== req.clock { req.clock?.mark(.sttStart) }
        if let o = speculated, !o.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // SpeculativeASR hat den Pegel bereits über SpeechActivity geprüft (Schnitt nur nach Sprache);
            // ein zweiter SpeechGate-Vollscan über den ganzen Clip kostet nur Zeit.
            stt = (o.text, o.ms, .neuralEngine, o)
        } else if let r = recognized, !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // StreamingASR hat SpeechActivity während der Aufnahme geprüft; kein erneuter Vollscan über 20 min.
            stt = (r.text.trimmingCharacters(in: .whitespacesAndNewlines), r.ms, .neuralEngine, nil)
        } else {
            do {
                if let prepared, prepared.clock === req.clock { stt = try await prepared.task.value }
                else { stt = try await recognize(samples, terms: req.boostTerms) }
            } catch {
                return DictationOutcome(kind: .sttFailed(error.localizedDescription))
            }
        }
        req.clock?.mark(.sttDone)
        let postStart = DictationTimings.now
        // seltene TDT-Schleife am Äußerungsende („Bitte. Bitte. Bitte.“) auch im Einzeldurchgang abfangen
        stt.text = StreamCut.collapseRepetitionLoops(stt.text)
        var out = DictationOutcome(kind: .nothingRecognized, sttMs: stt.ms, route: stt.route)
        guard !stt.text.isEmpty else { return out }
        out.recognitionEngine = stt.output?.engine
        if let o = stt.output { await onRecognized?(o) }

        var privacy = self.privacy(for: req)
        /// Textspeicher und Verlauf nur für normale Diktate; die Verlaufs-ID gehört zum Ergebnis (Auto-Lernen)
        func save(_ e: DictationStore.Entry, polishMs: Double? = nil) {
            guard privacy == nil else { return }
            let start = DictationTimings.now
            defer { req.timings?.finish(.persist_ms, since: start) }
            store?.append(e)
            if let history, let id = history.record(app: e.app, mode: e.mode, raw: e.raw, text: e.text, sttMs: stt.ms, polishMs: polishMs, recording: e.recording) {
                out.id = id
            }
        }

        var final = stt.text
        // „Speicher das als Snippet Kalender-Link“ bei markiertem Text: anlegen statt umschreiben, Auswahl bleibt
        if let sel = req.ctx.selectedText, !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !req.ctx.secure,
           privacy == nil || privacy == .incognito, let saveSnippet, let name = SnippetEngine.saveCommand(stt.text) {
            switch saveSnippet(name, sel) {
            case .added(let sn), .updated(let sn): out.kind = .snippetSaved(trigger: sn.trigger, id: sn.id)
            case .invalid(let why): out.kind = .snippetInvalid(why)
            }
            out.privacy = privacy
            return out
        }
        if req.rewrite, let sel = req.ctx.selectedText {
            // Umschreiben nur mit Apple Intelligence auf diesem Mac; geht das nicht, bleibt die Auswahl unverändert
            var rewritten: String?
            if let polisher, polisher.canRewrite {
                let r = await polisher.rewrite(selectedText: sel, instruction: stt.text)
                if let t = r.text { rewritten = t; out.polishTier = .appleIntelligence } else { out.guardFallbackReason = r.reason }
                out.polishMs = r.ms
            }
            guard let rewritten else {
                // Auswahl nie ersetzen; die Anweisung bleibt im Speicher (außer privat)
                save(entry(req, raw: stt.text, text: stt.text, route: stt.route, status: "rewrite_failed"))
                out.kind = .rewriteUnavailable; out.text = stt.text; out.privacy = privacy
                return out
            }
            final = rewritten
        } else {
            let started = Date()
            if let dictationProfile {
                final = dictationProfile.process(stt.text, terms: glossary.terms, aliases: glossary.aliases, screen: req.terms)
            } else if let polisher {
                let r = await polisher.polish(stt.text, mode: req.mode, rawMode: req.rawMode, contextTerms: req.terms)
                final = r.text; out.polishTier = r.tier; out.guardFallbackReason = r.guardFallbackReason
            } else {
                final = LocalPostprocess.process(stt.text, terms: glossary.terms, aliases: glossary.aliases, screenTerms: req.terms)
            }
            out.polishMs = Date().timeIntervalSince(started) * 1000
        }
        req.clock?.mark(.polishDone)
        let currentApp = frontApp()
        let appSwitched = req.app != nil && currentApp != nil && currentApp != req.app
        out.appSwitched = appSwitched
        if privacy == nil, Settings.isExcluded(currentApp, in: excludedApps) { privacy = .excludedApp }

        // Ab hier wird das Ziel angefasst: seriell auf den Vorgänger warten (nur Cursor + Paste halten die Sperre).
        await waitForPasteTurn()

        // Bei B konnte der Cursor noch vor A stehen. Nur die Umgebung der Einfügemarke
        // auffrischen, weder Glossar noch Umschreibauftrag aus einem späteren Feld ableiten.
        var cursor = req.ctx
        var newSelection = false
        if followsPending, privacy == nil, !appSwitched, !req.rewrite, !req.ctx.hasSelection,
           req.mode != .code, req.appAtKeyUp == nil || req.appAtKeyUp == currentApp,
           let target = returnTarget, target.focused() {
            let state = target.state()
            if let range = state.range, range.length > 0 {
                newSelection = true
            } else if let value = state.value, let range = state.range, range.length == 0,
                      range.location >= 0, range.location <= value.utf16.count,
                      let point = Range(NSRange(location: range.location, length: 0), in: value)?.lowerBound {
                cursor.before = point == value.startIndex ? nil : String(value[..<point].suffix(300))
                cursor.after = point == value.endIndex ? nil : String(value[point...].prefix(120))
            }
        }
        final = final.trimmingCharacters(in: .whitespacesAndNewlines)
        if !req.rewrite, dictationProfile?.formatting != false {
            // Kontext-Chamäleon + Voice-Snippets: Form je Ziel, Auslöser → Text; danach die Satzanpassung an den Cursor.
            // Bei App-Wechsel während des Sprechens zählen Modus und Feldform der App, die jetzt vorne ist.
            let mode = appSwitched ? ModeTable.mode(for: currentApp) : req.mode
            let profile = ContextChameleon.profile(mode: mode, bundleID: appSwitched ? currentApp : (currentApp ?? req.app),
                                                   singleLineField: appSwitched ? nil : req.ctx.singleLineField)
            let midText = !appSwitched && cursor.before != nil
            let polished = final
            func shape(form: Bool, expand: Bool) -> (text: String, hits: [SnippetEngine.Hit]) {
                var t = form ? ContextChameleon.apply(polished, (midText && (profile == .mail || profile == .notes)) ? .standard : profile) : polished
                var hits: [SnippetEngine.Hit] = []
                if expand, privacy != .secure {
                    let e = SnippetEngine.expand(t, snippets: snippets, fill: fillPlaceholders)
                    t = e.text; hits = e.hits
                }
                if hits.count == 1, hits[0].alone {
                    if !appSwitched, cursor.needsLeadingSpace { t = " " + t }   // ein Snippet allein bleibt wörtlich, wie angelegt
                } else if !appSwitched {
                    t = ContextText.adapt(t, to: cursor)
                }
                return (t, hits)
            }
            let full = shape(form: true, expand: true)
            final = full.text
            out.form = profile
            out.snippetHits = full.hits
            let unformed = shape(form: false, expand: true).text
            if unformed != final { out.formOriginal = unformed }
            if !full.hits.isEmpty { out.literal = shape(form: true, expand: false).text }
        }
        guard !final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return out }
        // braucht Wortzeiten der vollen Erkennung: nicht beim Streaming (lange Diktate)
        // Modus der App, in die jetzt eingefügt wird (T3 Code = Agent-Chat, nicht Editor)
        let voiceMode = ExpressiveVoice.mode(appSwitched ? ModeTable.mode(for: currentApp) : req.mode,
                                             bundleID: appSwitched ? currentApp : (currentApp ?? req.app ?? req.ctx.bundleID))
        if !req.rewrite, req.expressiveVoice, voiceMode != .code, out.snippetHits.isEmpty, let o = stt.output {
            let next = appSwitched ? nil : cursor.after?.trimmingCharacters(in: .whitespaces).first
            final = ExpressiveVoice.apply(text: final, tokens: o.tokens, pieces: o.pieces, samples: samples, mode: voiceMode,
                                          allowExclamation: !(next.map { $0.isLowercase || $0.isNumber } ?? false))
        }
        out.text = final
        req.timings?.finish(.post_ms, since: postStart)

        // Einfüge-Sperre 1: echtes Passwortfeld oder Secure Input. Nie einfügen, nie auf die Platte und nie ungefragt
        // in die System-Zwischenablage: der Text liegt im flüchtigen Rettungs-Puffer, „Einfügen“ holt ihn bewusst.
        if (!appSwitched && req.ctx.secure) || secureNow() {
            if privacy == nil { privacy = .secure }
            out.privacy = privacy
            rescue(final, true, .secureField)
            out.kind = .rescued(.secureField)
            return out
        }
        out.privacy = privacy
        // Einfüge-Sperre 2: nach dem Loslassen in eine andere App gewechselt → nie am falschen Ziel einfügen, kein Return
        if let atKeyUp = req.appAtKeyUp, let currentApp, currentApp != atKeyUp {
            save(entry(req, raw: stt.text, text: final, route: stt.route, status: "rescued", app: atKeyUp), polishMs: out.polishMs)
            rescue(final, privacy != nil, .appSwitched)
            out.kind = .rescued(.appSwitched)
            return out
        }
        // Der Text liegt vor dem Einfügen sicher in der Textdatei. Der Verlauf (SQLite, wartet bei fremdem Zugriff bis zu 2 s)
        // schreibt daneben und hält das Einfügen nie auf.
        var historyID: Task<Int?, Never>?
        if privacy == nil {
            let e = entry(req, raw: stt.text, text: final, route: stt.route, status: "pending", app: currentApp ?? req.app)
            let start = DictationTimings.now
            store?.append(e)
            req.timings?.finish(.persist_ms, since: start)
            if let history {
                historyID = Task.detached(priority: .userInitiated) { [sttMs = stt.ms, polishMs = out.polishMs] in
                    history.record(app: e.app, mode: e.mode, raw: e.raw, text: e.text, sttMs: sttMs, polishMs: polishMs, ts: e.ts, recording: e.recording)
                }
                if store == nil { _ = await historyID?.value }   // ohne Textdatei ist der Verlauf die einzige Sicherung
            }
        }
        if let action = dictationProfile?.delivery, action != .pasteAndCopy {
            out.id = await historyID?.value
            if action.permitted(privateContext: privacy != nil, deviceOnly: deviceOnly),
               profileDelivery?(final, out.id) == true {
                out.kind = action == .clipboardOnly ? .pasted(.clipboardOnly) : .routed(action)
            } else {
                rescue(final, privacy != nil, .notDelivered)
                out.kind = .rescued(.notDelivered)
            }
            return out
        }
        out.insertedApp = currentApp ?? req.app
        let lostOriginal = !stillCurrent() && originalFieldFocused?() == false
        if lostOriginal || newSelection || returnTarget?.focused() == false || (privacy != nil && req.appAtKeyUp != nil && currentApp == nil) {
            rescue(final, privacy != nil, .focusChanged)
            out.kind = .rescued(.focusChanged)
            endTurn()
            out.id = await historyID?.value
            return out
        }
        // Voice-Edit: Ziel (App/PID, Feld, Auswahlbereich, Ausgangstext) unmittelbar vor dem Ersetzen erneut prüfen.
        if req.rewrite, req.requiresVoiceEditTarget || req.voiceEditTarget != nil {
            guard let target = req.voiceEditTarget, target.verify() else {
                rescue(final, privacy != nil, .focusChanged)
                out.kind = .rescued(.focusChanged)
                endTurn()
                out.id = await historyID?.value
                return out
            }
        }
        let confirmed = req.sendEnter && stillCurrent() ? returnTarget?.confirmation(for: final) : nil
        let pasteStart = DictationTimings.now
        let result = privacy != nil ? await (pastePrivately ?? paste)(final) : await paste(final)
        req.clock?.mark(.inserted)
        req.timings?.finish(.paste_ms, since: pasteStart)
        // ⌘V gesendet, aber ohne AX-Verifikation (Chromium/Electron/Terminal): Normalfall, kein Fehler.
        // Der Text landet still im flüchtigen Rettungs-Puffer (10 min, auch privat), die Pille bleibt ruhig.
        if result == .sentUnconfirmed {
            rescue(final, privacy != nil, .notDelivered)
            out.kind = .pasted(.sentUnconfirmed)
            endTurn()
            out.id = await historyID?.value
            return out
        }
        if let reason = result.rescueReason {
            rescue(final, privacy != nil, reason)
            out.kind = .rescued(reason)
            endTurn()
            out.id = await historyID?.value
            return out
        }
        out.kind = .pasted(result)
        if result == .pasted, Self.needsInsertionProof(rewrite: req.rewrite, form: out.form, formOriginal: out.formOriginal,
                                                       snippetHits: out.snippetHits.count, hasLiteral: out.literal != nil) {
            out.insertionProof = InsertionProof.capture(inserted: final, app: currentApp ?? req.app)
        }
        if req.sendEnter, result == .pasted {
            // Den bisherigen Abstand nur für bestätigbare Ziele einhalten. Nach dem Warten erneut prüfen.
            if confirmed != nil, stillCurrent() { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled, stillCurrent(), confirmed?() == true, stillCurrent() else {
                rescue(final, privacy != nil, .sendUnconfirmed)
                out.kind = .rescued(.sendUnconfirmed)
                endTurn()
                out.id = await historyID?.value
                return out
            }
            sendReturn()
            out.sent = true
        }
        endTurn()
        out.id = await historyID?.value
        return out
    }

    private func entry(_ req: DictationRequest, raw: String, text: String, route: STTRoute, status: String, app: String? = nil) -> DictationStore.Entry {
        DictationStore.Entry(ts: Date().timeIntervalSince1970, raw: raw, text: text, app: app ?? req.app,
                             mode: req.rewrite ? "rewrite" : req.mode.rawValue, stt: route.rawValue,
                             recording: req.recording?.lastPathComponent, status: status)
    }
}

/// Reihenfolge beim Loslassen reservieren. Ton, Datei, Kontext und Streaming dürfen unabhängig
/// fertig werden. Erst die Übergabe wartet auf den Vorgänger, auch bei einer übersprungenen Aufnahme.
@MainActor
final class SerialQueue {
    typealias Delivery = @MainActor () async -> Void
    private var tail: Task<Void, Never>?
    private var outstanding = 0
    var hasPending: Bool { outstanding > 0 }

    @discardableResult
    func enqueue(_ prepare: @escaping @MainActor () async -> Delivery?) -> Task<Void, Never> {
        let previous = tail
        outstanding += 1
        let job = Task {
            defer { outstanding -= 1 }
            let delivery = await prepare()
            await previous?.value
            await delivery?()
        }
        tail = job
        return job
    }

    func run(_ work: @escaping Delivery) async {
        await enqueue { work }.value
    }
}

/// Ticket einer geordneten Übergabe; wird ausschließlich auf dem Main-Actor berührt.
final class DeliveryTicket: @unchecked Sendable {
    fileprivate var granted = false
    fileprivate var finished = false
    fileprivate var continuation: CheckedContinuation<Void, Never>?
}

/// Geordnete Übergabe-Tickets: Erkennung/Politur/WAV/Verlauf/HUD laufen frei parallel; nur der Ziel-Paste samt
/// Cursor-Anpassung nimmt der Reihe nach ein Ticket. Release ist idempotent, damit frühe Ausgänge (kein Paste)
/// das nächste Diktat nie blockieren.
@MainActor
final class DeliveryGate {
    typealias Ticket = DeliveryTicket
    private var active: Ticket?
    private var waiters: [Ticket] = []

    var isIdle: Bool { active == nil }

    func reserve() -> Ticket {
        let ticket = Ticket()
        if active == nil {
            active = ticket
            ticket.granted = true
            ticket.finished = false
        } else {
            waiters.append(ticket)
        }
        return ticket
    }

    func wait(_ ticket: Ticket) async {
        if ticket.granted { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if ticket.granted {
                continuation.resume()
            } else {
                ticket.continuation = continuation
            }
        }
    }

    func release(_ ticket: Ticket) {
        guard !ticket.finished else { return }
        ticket.finished = true
        if let continuation = ticket.continuation {
            ticket.continuation = nil
            continuation.resume()
        }
        guard active === ticket else { return }
        while let next = waiters.first {
            waiters.removeFirst()
            guard !next.finished else { continue }
            active = next
            next.granted = true
            if let continuation = next.continuation {
                next.continuation = nil
                continuation.resume()
            }
            return
        }
        active = nil
    }
}
