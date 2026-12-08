import Foundation
import TellCore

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
    /// App vorne beim Loslassen (nil = unbekannt). Wechsel danach = Diktat wird gerettet statt am falschen Ziel eingefügt.
    var appAtKeyUp: String? = nil
    /// „Erneut umwandeln“ auf einer geretteten Aufnahme: die Datei bleibt in jedem Ausgang liegen, auch wenn gerade
    /// Inkognito, ein Passwortfeld oder eine ausgeschlossene App aktiv ist (sie ist vielleicht die einzige Kopie).
    var keepRecording: Bool = false
}

/// Warum ein Diktat keine Spur hinterlässt (kein Verlauf, keine WAV, kein Lernen)
enum PrivacyReason: String, Sendable { case incognito, excludedApp, secure }

/// Erkennung läuft immer auf der Neural Engine in der App (kein Daemon-Rückfall mehr)
enum STTRoute: String, Sendable { case neuralEngine = "ane" }

struct DictationOutcome: Sendable {
    enum Kind: Sendable, Equatable {
        case pasted(PasteResult)
        /// Passwort-/Secure-Feld: nie eingefügt, Text liegt im Speicher
        case secureKept
        case nothingRecognized
        /// Umschreiben der Auswahl ging nicht (kein Apple Intelligence, Schutzregel, Frist): Auswahl bleibt unverändert
        case rewriteUnavailable
        /// keine Erkennung erreichbar: Aufnahme bleibt gesichert
        case sttFailed(String)
        /// nicht eingefügt, im Rettungs-Puffer (1-Klick „Einfügen“, ⌃⌥V); nie ungefragt in der Zwischenablage
        case rescued(RescueReason)
        /// „Speicher das als Snippet …“ bei markiertem Text: Snippet angelegt, Auswahl unverändert
        case snippetSaved(trigger: String, id: String)
        case snippetInvalid(String)
    }
    var kind: Kind
    var text: String = ""
    var id: Int?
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
}

extension DictationOutcome {
    /// Was das HUD am Ende sagt (nil = Erfolgsanzeige mit Latenz)
    var hudMessage: String? {
        switch kind {
        case .nothingRecognized:
            return privacy == nil && recordingKept ? "Nichts erkannt – Aufnahme im Menü gesichert" : "Nichts erkannt"
        case .rewriteUnavailable:
            return guardFallbackReason == nil ? "Umschreiben braucht Apple Intelligence – Auswahl unverändert"
                : "Umschreiben nicht sicher – Auswahl unverändert"
        case .sttFailed:
            if recordingKept { return "Aufnahme gesichert – im Menü erneut umwandeln" }
            return privacy == nil ? "Nicht erkannt – Aufnahme ließ sich nicht sichern" : "Nicht erkannt – privat, keine Aufnahme gespeichert"
        case .secureKept: return "Passwortfeld – in Zwischenablage kopiert"
        case .rescued, .snippetSaved, .pasted(.notDelivered): return nil
        case .snippetInvalid(let why): return "Snippet nicht gespeichert. \(why)"
        case .pasted(.clipboardOnly): return "In der Zwischenablage – mit ⌘V einfügen"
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
    /// Wartet (höchstens `timeout` s) darauf, dass die Neural Engine lädt; nil = kam nicht
    var waitForLocal: @Sendable (TimeInterval) async -> LocalTranscribe? = { _ in nil }
    var paste: @MainActor (String) async -> PasteResult
    var sendReturn: @MainActor () -> Void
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
    /// Die WAV wird parallel zur Erkennung abgeschlossen (Hebel 5). Wer die Datei anfasst (Löschen bei privaten
    /// Diktaten), wartet vorher hierauf.
    var recordingFinalized: @Sendable () async -> Void = {}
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

    /// `recordingIntact` für ein frisches Diktat: gesichert nur, wenn der Spool vollständig auf die Platte kam und die
    /// Datei genau diese ist (Platte voll → unvollständig, das HUD sagt dann nie „gesichert“).
    nonisolated static func spoolIntact(_ finalizing: Task<RecordingSpool.Finalized, Never>) -> @Sendable (URL) async -> Bool {
        { url in
            let f = await finalizing.value
            return f.complete && f.url?.standardizedFileURL == url.standardizedFileURL && FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// Sprach-Gate: Aufnahme ohne Sprache (Stille, Rauschen, Klick) -> „Nichts erkannt“, kein Modell
    var speechGate = SpeechGate.enabled

    /// Volle Erkennung der Neural Engine mit Wortzeiten. Lädt das Modell noch, wird bis `localWait` gewartet; hängt es
    /// über die Frist oder wirft es, kommt der Fehler zurück und die Aufnahme bleibt gesichert (nie ein zweiter Prozess).
    func recognize(_ samples: [Int16], _ req: DictationRequest) async throws -> (text: String, ms: Double, route: STTRoute, output: LocalSTT.Output?) {
        if speechGate, SpeechGate.pre(LocalSTT.floats(samples)) != nil { return ("", 0, .neuralEngine, nil) }
        var local = self.local
        if local == nil {
            onStatus("Erkennung lädt … Aufnahme ist gesichert")
            local = await waitForLocal(localWait)
        }
        guard let local else { throw LocalSTT.STTError.notReady }
        let seconds = Double(samples.count) / 16_000
        let terms = req.boostTerms
        let res = await LocalSTT.withBudget(ms: localBudget(seconds) * 1000) { () async -> Result<LocalSTT.Output, Error> in
            do { return .success(try await local(samples, terms)) } catch { return .failure(error) }
        }
        switch res {
        case .done(.success(let o)): return (o.text, o.ms, .neuralEngine, o)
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
        if out.privacy != nil, !req.keepRecording, let rec = req.recording {
            await recordingFinalized()
            try? FileManager.default.removeItem(at: rec)
        }
        // „gesichert“ nur mit vollständiger, vorhandener Datei (Platte voll oder Datei fehlt: das HUD lügt nicht)
        if let rec = req.recording, out.privacy == nil || req.keepRecording {
            out.recordingKept = await recordingIntact(rec)
        } else {
            out.recordingKept = false
        }
        return out
    }

    private func process(samples: [Int16], _ req: DictationRequest, recognized: (text: String, ms: Double)?,
                         speculated: LocalSTT.Output?) async -> DictationOutcome {
        var stt: (text: String, ms: Double, route: STTRoute, output: LocalSTT.Output?)
        req.clock?.mark(.sttStart)
        if let o = speculated, !o.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // gleiche Pegelprüfung wie die volle Erkennung, auf dem ganzen Clip
            if speechGate, SpeechGate.pre(LocalSTT.floats(samples)) != nil {
                return DictationOutcome(kind: .nothingRecognized, sttMs: 0, route: .neuralEngine)
            }
            stt = (o.text, o.ms, .neuralEngine, o)
        } else if let r = recognized, !r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if speechGate, SpeechGate.pre(LocalSTT.floats(samples)) != nil {
                return DictationOutcome(kind: .nothingRecognized, sttMs: 0, route: .neuralEngine)
            }
            stt = (r.text.trimmingCharacters(in: .whitespacesAndNewlines), r.ms, .neuralEngine, nil)
        } else {
            do { stt = try await recognize(samples, req) } catch {
                return DictationOutcome(kind: .sttFailed(error.localizedDescription))
            }
        }
        req.clock?.mark(.sttDone)
        // seltene TDT-Schleife am Äußerungsende („Bitte. Bitte. Bitte.“) auch im Einzeldurchgang abfangen
        stt.text = StreamCut.collapseRepetitionLoops(stt.text)
        var out = DictationOutcome(kind: .nothingRecognized, sttMs: stt.ms, route: stt.route)
        guard !stt.text.isEmpty else { return out }

        var privacy = self.privacy(for: req)
        /// Textspeicher und Verlauf nur für normale Diktate; die Verlaufs-ID gehört zum Ergebnis (Auto-Lernen)
        func save(_ e: DictationStore.Entry, polishMs: Double? = nil) {
            guard privacy == nil else { return }
            store?.append(e)
            if let history, let id = history.record(app: e.app, mode: e.mode, raw: e.raw, text: e.text, sttMs: stt.ms, polishMs: polishMs) {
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
            if let polisher {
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

        final = final.trimmingCharacters(in: .whitespacesAndNewlines)
        if !req.rewrite {
            // Kontext-Chamäleon + Voice-Snippets: Form je Ziel, Auslöser → Text; danach die Satzanpassung an den Cursor.
            // Bei App-Wechsel während des Sprechens zählen Modus und Feldform der App, die jetzt vorne ist.
            let mode = appSwitched ? ModeTable.mode(for: currentApp) : req.mode
            let profile = ContextChameleon.profile(mode: mode, bundleID: appSwitched ? currentApp : (currentApp ?? req.app),
                                                   singleLineField: appSwitched ? nil : req.ctx.singleLineField)
            let midText = !appSwitched && req.ctx.before != nil
            let polished = final
            func shape(form: Bool, expand: Bool) -> (text: String, hits: [SnippetEngine.Hit]) {
                var t = form ? ContextChameleon.apply(polished, (midText && (profile == .mail || profile == .notes)) ? .standard : profile) : polished
                var hits: [SnippetEngine.Hit] = []
                if expand, privacy != .secure {
                    let e = SnippetEngine.expand(t, snippets: snippets, fill: fillPlaceholders)
                    t = e.text; hits = e.hits
                }
                if hits.count == 1, hits[0].alone {
                    if !appSwitched, req.ctx.needsLeadingSpace { t = " " + t }   // ein Snippet allein bleibt wörtlich, wie angelegt
                } else if !appSwitched {
                    t = ContextText.adapt(t, to: req.ctx)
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
            let next = appSwitched ? nil : req.ctx.after?.trimmingCharacters(in: .whitespaces).first
            final = ExpressiveVoice.apply(text: final, tokens: o.tokens, pieces: o.pieces, samples: samples, mode: voiceMode,
                                          allowExclamation: !(next.map { $0.isLowercase || $0.isNumber } ?? false))
        }
        out.text = final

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
        save(entry(req, raw: stt.text, text: final, route: stt.route, status: "pending", app: currentApp ?? req.app), polishMs: out.polishMs)
        out.insertedApp = currentApp ?? req.app
        let result = privacy != nil ? await (pastePrivately ?? paste)(final) : await paste(final)
        req.clock?.mark(.inserted)
        if result == .notDelivered {
            // ⌘V kam nachweislich nicht an: retten, kein zweiter Versuch, kein Return
            rescue(final, privacy != nil, .notDelivered)
            out.kind = .rescued(.notDelivered)
            return out
        }
        out.kind = .pasted(result)
        if req.sendEnter, result == .pasted {
            try? await Task.sleep(for: .milliseconds(60))
            sendReturn()
            out.sent = true
        }
        return out
    }

    private func entry(_ req: DictationRequest, raw: String, text: String, route: STTRoute, status: String, app: String? = nil) -> DictationStore.Entry {
        DictationStore.Entry(ts: Date().timeIntervalSince1970, raw: raw, text: text, app: app ?? req.app,
                             mode: req.rewrite ? "rewrite" : req.mode.rawValue, stt: route.rawValue,
                             recording: req.recording?.lastPathComponent, status: status)
    }
}

/// Arbeit strikt nacheinander (FIFO) auf dem Main-Actor: jeder Auftrag wartet, bis der vorige fertig ist.
@MainActor
final class SerialQueue {
    private var tail: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> Void) async {
        let prev = tail
        let t = Task { @MainActor in
            await prev?.value
            await work()
        }
        tail = t
        await t.value
    }
}
