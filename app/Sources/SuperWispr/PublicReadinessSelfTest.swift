import AppKit
import Foundation
import Sparkle
import TellCore

/// 3.9.0: Standalone-Modus (seit 5.1 der einzige Weg, ohne Daemon/Python), erster Start mit Modell-Download, universelle Oberfläche, Motion, Auto-Update.
@MainActor
enum PublicReadinessSelfTest {
    static func run(report: (String, Bool, String) -> Void) async {
        fillers(report)
        glossary(report)
        process(report)
        await standalone(report)
        await provisioning(report)
        surface(report)
        motion(report)
        updates(report)
        await feedback(report)
    }

    /// Zählt Versand-Aufrufe, geht nie ins Netz
    final class FakeFeedbackTransport: FeedbackTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [URLRequest] = []
        let reply: (Data, Int)
        init(reply: (Data, Int)) { self.reply = reply }
        var calls: [URLRequest] { lock.withLock { _calls } }
        func send(_ request: URLRequest) async throws -> (Data, Int) {
            lock.withLock { _calls.append(request) }
            return reply
        }
    }

    /// Feedback-Sheet: Diagnose ohne Pfade, Namen und eigene Begriffe; JSON wie im Worker; Schalter „Diagnose anhängen“
    /// greift; kein Netz, bevor „Meldung absenden“ geklickt wird
    private static func feedback(_ report: (String, Bool, String) -> Void) async {
        let info: [String: Any] = ["CFBundleShortVersionString": "5.5.1", "CFBundleVersion": "38"]
        let os = OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0)
        let privateTerms = ["maxmuster", "Max Muster", "Kunde Nord", "Supabase"]
        let leakyNotes = ["Mikrofon nicht verfügbar: /Users/maxmuster/Library/x.wav", "Fehler bei Kunde Nord",
                          "maxmuster darf nicht", "Datei ~/Desktop/a.m4a fehlt", "Supabase lädt nicht", "Mail an a@b.de"]
        let built = leakyNotes.map {
            FeedbackDiagnostics.build(info: info, os: os, architecture: "arm64", memoryBytes: 32 * 1_073_741_824, sttReady: true,
                                      sttLoading: false, micAuthorized: true, accessibility: false, screenCapture: true,
                                      speechEngine: "cohere-nano-metal", runningFromDiskImage: false,
                                      statusNote: $0, privateTerms: privateTerms)
        }
        let banned = ["/Users/", "~/", "maxmuster", "Max Muster", "Kunde Nord", "Supabase", ".wav", ".m4a", "@"]
        let leaks = built.flatMap { d in banned.filter { d.text.contains($0) } }
        let calm = FeedbackDiagnostics.build(info: info, os: os, architecture: "arm64", memoryBytes: 16 * 1_073_741_824, sttReady: false,
                                             sttLoading: true, micAuthorized: false, accessibility: true, screenCapture: false,
                                             speechEngine: "/Users/maxmuster/evil.mlmodelc", runningFromDiskImage: true,
                                             statusNote: "Sprachmodell nicht geladen \u{2013} neuer Versuch in einer Minute", privateTerms: privateTerms)
        let first = built[0]
        let diagOK = leaks.isEmpty && built.allSatisfy { $0.note == nil }
            && first.lines == ["Tell 5.5.1 (Build 38)", "macOS 26.1", "Mac: arm64, 32 GB RAM", "Spracherkennung: Bereit (cohere-nano-metal)",
                               "Mikrofon: erlaubt", "Bedienungshilfen: fehlt", "Bildschirmaufnahme: erlaubt"]
            && calm.note == "Sprachmodell nicht geladen, neuer Versuch in einer Minute" && calm.speech == "Lädt"
            && calm.speechEngine == "unbekannt" && calm.screenCapture == "fehlt"
            && calm.lines.contains("Startort: Disk-Image") && !calm.text.contains("maxmuster")
            && calm.microphone == "fehlt" && calm.memoryGB == 16
        report("Feedback: Diagnose nur Technik (Version, macOS, arm64, RAM, Erkennung+Engine, Freigaben inkl. Bildschirmaufnahme, Disk-Image), 0 Pfade, Namen, Adressen oder eigene Begriffe",
               diagOK, "Lecks \(leaks) · \(first.lines) · Hinweis \(calm.note ?? "nil")")

        // JSON wie im Worker, Schalter aus = keine Technik
        let on = FeedbackPayload.make(kind: .bug, summary: "  Pille bleibt stehen ", details: "Nach dem Einfügen bleibt sie sichtbar.",
                                      contact: "", includeDiagnostics: true, diagnostics: first)
        let off = FeedbackPayload.make(kind: .idea, summary: "Dunkler Modus", details: "Eigene Farbe für die Pille wäre schön.",
                                       contact: " ich@example.com ", includeDiagnostics: false, diagnostics: first)
        let keys = ["kind", "platform", "source", "summary", "details", "appVersion", "osVersion", "diagnostics", "contact"]
        let obj = (try? on.json()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let offObj = (try? off.json()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let payloadOK = obj.map { Set($0.keys) == Set(keys) } == true
            && obj?["kind"] == "bug" && obj?["platform"] == "mac" && obj?["source"] == "app" && obj?["summary"] == "Pille bleibt stehen"
            && obj?["diagnostics"] == first.text && obj?["appVersion"] == "Tell 5.5.1 (Build 38)" && obj?["osVersion"] == "macOS 26.1"
            && offObj?["kind"] == "idea" && offObj?["diagnostics"] == "" && offObj?["appVersion"] == "" && offObj?["osVersion"] == ""
            && offObj?["contact"] == "ich@example.com"
        let req = try? FeedbackClient.request(for: on)
        let reqOK = req?.url?.absoluteString == "https://feedback.usetell.app/v1/feedback" && req?.httpMethod == "POST"
            && req?.value(forHTTPHeaderField: "Content-Type") == "application/json" && req?.timeoutInterval == 15
            && req?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } != nil
            && (try? FeedbackClient.request(for: on, endpoint: URL(string: "http://feedback.usetell.app/v1/feedback")!)) == nil
        report("Feedback: gültiges JSON (kind, platform mac, source app, …), Diagnose-Schalter aus = Version, macOS und Diagnose leer, POST nur HTTPS mit 15 s Frist",
               payloadOK && reqOK, "Felder \(obj?.keys.sorted() ?? []) · aus \(offObj ?? [:]) · Anfrage \(reqOK)")

        // kein Netz vor dem Klick; Antwort mit Ticket-Nummer, Fehler ruhig, Ausweg im Browser
        let ticket = "fb-20261206101500-0a1b2c3d"
        let good = FakeFeedbackTransport(reply: (Data(#"{"ok":true,"id":"\#(ticket)"}"#.utf8), 201))
        let model = FeedbackModel(diagnostics: first, transport: good)
        model.summary = "Pille bleibt"
        model.details = "kurz"
        model.includeDiagnostics = false
        model.showDiagnostics = true
        await model.submit()   // zu kurz: kein Versand
        let before = good.calls.count
        model.details = "Nach dem Einfügen bleibt sie stehen."
        await model.submit()
        let sentBody = good.calls.first?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
        let limited = await FeedbackClient.send(on, transport: FakeFeedbackTransport(reply: (Data(#"{"ok":false,"error":"rate_limited"}"#.utf8), 429)))
        let fakeID = await FeedbackClient.send(on, transport: FakeFeedbackTransport(reply: (Data(#"{"ok":true,"id":"../etc"}"#.utf8), 201)))
        let browser = FeedbackClient.browserURL(version: "5.5.1").absoluteString
        let netOK = before == 0 && good.calls.count == 1 && model.phase == .sent(id: ticket) && sentBody?["diagnostics"] == ""
            && { if case .failed = limited { return true }; return false }() && { if case .failed = fakeID { return true }; return false }()
            && browser == "https://usetell.app/support/?source=app&platform=mac&version=5.5.1#melden"
        report("Feedback: 0 Netz vor „Meldung absenden“, danach genau 1 Anfrage, Ticket-ID geprüft, Fehler ruhig, Ausweg im Browser",
               netOK, "vorher \(before) · danach \(good.calls.count) · \(model.phase) · \(browser)")
    }

    private static func check(_ cases: [(String, String)], _ f: (String) -> String) -> [String] {
        cases.compactMap { input, want in
            let got = f(input)
            return got == want ? nil : "„\(input)“ → „\(got)“ statt „\(want)“"
        }
    }

    private static func fillers(_ report: (String, Bool, String) -> Void) {
        let removed = [
            ("Ähm, ich komme morgen.", "Ich komme morgen."),
            ("Ich komme, äh, morgen.", "Ich komme, morgen."),
            ("Ich komme ähm morgen", "Ich komme morgen"),
            ("Das war's, ähm.", "Das war's."),
            ("Kommst du ähm?", "Kommst du?"),
            ("Gut. Ähm. Weiter geht's.", "Gut. Weiter geht's."),
            ("Gut. Ähm, dann los.", "Gut. Dann los."),
            ("Und äh ähm öhm öh mhm hmm dann", "Und dann"),
            ("Ähm… ich glaube schon", "Ich glaube schon"),
            ("Das passt, ähm", "Das passt"),
            ("Ähm.", ""),
            ("Hmm, ähhh, okay!", "Okay!"),
            ("Ähm, iPhone laden", "iPhone laden"),
            ("Zeile eins.\nÄhm, Zeile zwei.", "Zeile eins.\nZeile zwei."),
            ("Uhm, let me check that, uhm.", "Let me check that."),
            // wie früher der Daemon: doppelte Leerzeichen der Erkennung und „ .“ weg, Absätze und „.NET“ bleiben
            ("Also Beispiel  20, die Abschlüsse .", "Also Beispiel 20, die Abschlüsse."),
            ("Zeile eins.\n\nZeile zwei mit .NET", "Zeile eins.\n\nZeile zwei mit .NET"),
            (". Warte, geht's.", "Warte, geht's."),
        ]
        let wrong = check(removed, LocalPostprocess.stripFillers)
        report("Zögerlaute: raus, Groß/Klein und Satzzeichen sauber (\(removed.count) Fälle)", wrong.isEmpty, wrong.joined(separator: "; "))

        let untouched = ["Die Tour hat 500 hm Anstieg.", "Er kam um acht, eh klar.", "Der Ähre und die Öhre", "Rahm und Lehm", "HM verkauft Jeans.",
                         "Öffne ~/notes/hm.txt und äh-frei", "Schreib an hm@example.com", "Ohne Zögern bleibt der Satz, wie er ist."]
        let changed = check(untouched.map { ($0, $0) }, LocalPostprocess.stripFillers)
        report("Zögerlaute: Wörter, Pfade, Adressen und Abkürzungen bleiben unberührt", changed.isEmpty, changed.joined(separator: "; "))
    }

    private static func glossary(_ report: (String, Bool, String) -> Void) {
        let terms = ["GraphQL", "Supabase", "GitHub", "Next.js", "T3"]
        let aliases = ["graph ql": "GraphQL", "super base": "Supabase", "claude code": "Claude Code"]
        let cases = [
            ("die graph ql zahlen aus SUPABASE", "die GraphQL zahlen aus Supabase"),
            ("Super Base-Migration in github, dann next.js.", "Supabase-Migration in GitHub, dann Next.js."),
            ("Claude  Code und t3", "Claude Code und T3"),
            // nie mitten im Wort, nie in Adressen oder Pfaden
            ("supabasement graphqls githubber t35 xsupabase", "supabasement graphqls githubber t35 xsupabase"),
            ("https://github.com/supabase und info@supabase.io liegen in ./github/x",
             "https://github.com/supabase und info@supabase.io liegen in ./github/x"),
        ]
        let wrong = check(cases) { LocalPostprocess.snapTerms($0, terms: terms, aliases: aliases) }
        let noChain = LocalPostprocess.snapTerms("alpha", terms: [], aliases: ["alpha": "beta", "beta": "gamma"])
        let special = LocalPostprocess.snapTerms("sag dollar", terms: [], aliases: ["dollar": "$1 \\ (x)"])
        report("Glossar: Wortgrenzen, ohne Groß/Klein, keine Ketten, Sonderzeichen wörtlich",
               wrong.isEmpty && noChain == "beta" && special == "sag $1 \\ (x)"
               && LocalPostprocess.snapTerms("bleibt", terms: [], aliases: [:]) == "bleibt",
               (wrong + [noChain, special]).joined(separator: "; "))

        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-gloss-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("glossary.json")
        let absent = LocalPostprocess.loadGlossary(from: file)
        try? Data(#"{"terms":["GraphQL",7,""],"aliases":{"graph ql":"GraphQL","x":3},"pending":{}}"#.utf8).write(to: file)
        let loaded = LocalPostprocess.loadGlossary(from: file)
        try? Data("kaputt{".utf8).write(to: file)
        let broken = LocalPostprocess.loadGlossary(from: file)
        report("Glossar-Datei: fehlt/kaputt → leer, gültig → gelesen, falsche Typen übersprungen",
               absent.terms.isEmpty && absent.aliases.isEmpty && broken.terms.isEmpty
               && loaded.terms == ["GraphQL"] && loaded.aliases == ["graph ql": "GraphQL"],
               "\(loaded.terms) \(loaded.aliases)")
    }

    private static func process(_ report: (String, Bool, String) -> Void) {
        let three = LocalPostprocess.process("weiter, weiter, weiter")
        let four = LocalPostprocess.process("bitte. Bitte. Bitte. Bitte")
        report("Nativ: 3× „weiter“ bleibt (Betonung), 4× „bitte“ wird einmal", three == "weiter, weiter, weiter" && four == "bitte.",
               "„\(three)“ / „\(four)“")
        let input = "Ähm, die graph ql Zahlen für supabase."
        let full = LocalPostprocess.process(input, terms: ["Supabase"], aliases: ["graph ql": "GraphQL"])
        let bare = LocalPostprocess.process(input)
        report("Nativ: Begriffe + Aliase rasten ein (wie früher der Daemon-Roh-Modus), ohne Glossar bleibt der Text",
               full == "Die GraphQL Zahlen für Supabase." && bare == "Die graph ql Zahlen für supabase.", "„\(full)“ / „\(bare)“")

        // Tempo: typisches Diktat (~40 Wörter) mit Glossar in Lucas Größe (78 Begriffe, 51 Aliase); Median, weil der Mac oft voll ist
        let terms = (0..<78).map { "Begriff\($0)" }
        let aliases = Dictionary(uniqueKeysWithValues: (0..<51).map { ("alias \($0)", "Ziel\($0)") })
        let sample = "Ähm, ich schicke dir morgen die Zahlen aus dem Studio, äh, und danach schauen wir uns an, was bei alias 7 passiert ist, "
            + "bevor wir begriff12 ins Team geben und den Plan für nächste Woche festlegen."
        func median(_ body: () -> Void) -> Double {
            let ms = (0..<41).map { _ -> Double in
                let start = DispatchTime.now().uptimeNanoseconds
                body()
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            }.sorted()
            return ms[ms.count / 2]
        }
        let plain = median { _ = LocalPostprocess.process(sample) }
        let big = median { _ = LocalPostprocess.process(sample, terms: terms, aliases: aliases) }
        report("Nativ: Tempo (Median) ohne Glossar < 5 ms, mit großem Glossar < 20 ms", plain < 5 && big < 20,
               String(format: "%.3f ms ohne, %.3f ms mit 129 Einträgen", plain, big))
    }

    private static func standalone(_ report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, _ in LocalSTT.Output(text: "Ähm, hallo graph ql.", ms: 5) }
        do {
            let r = PipelineSelfTest.Rig()
            var p = r.pipeline(local: ane)
            p.glossary = (terms: [], aliases: ["graph ql": "GraphQL"])
            let out = await p.run(samples: samples, r.req())
            report("Nativ: Nachbearbeitung in der App, keine Warnung, Verlaufs-ID",
                   r.pasted == ["Hallo GraphQL."] && out.hudMessage == nil && out.id != nil && r.store.last()?.status == "pending"
                   && r.store.last()?.raw == "Ähm, hallo graph ql.",
                   "pasted=\(r.pasted) hud=\(out.hudMessage ?? "-")")
            let history = r.history.search("graphql")
            report("Nativ: Verlauf aus history.db (Suche ohne Groß/Klein in Roh- und Endtext)",
                   history.count == 1 && history[0].text == "Hallo GraphQL." && history[0].id == out.id && r.history.search("nichtda").isEmpty,
                   "\(history.map { $0.text ?? "" })")
        }
        do {   // schon beim Sprechen erkannt (Streaming): gleicher nativer Weg
            let r = PipelineSelfTest.Rig()
            let p = r.pipeline(local: ane)
            let out = await p.run(samples: samples, r.req(raw: true, enter: true), recognized: (text: "Äh, git status", ms: 3))
            report("Nativ: Streaming-Text + Roh-Modus + Enter", r.pasted == ["Git status"]
                   && r.enters == 1 && out.hudMessage == nil, "\(r.pasted)")
        }
        do {   // Erkennung wirft: nie ein Netzaufruf, Aufnahme bleibt
            let r = PipelineSelfTest.Rig()
            let p = r.pipeline(local: { _, _ in throw FakeError() })
            let out = await p.run(samples: samples, r.req())
            report("Nativ: Erkennung wirft → Aufnahme gesichert",
                   out.kind == .sttFailed("Attrappe: Fehler") && r.audioKept && r.pasted.isEmpty, "\(out.kind)")
        }
        do {   // Modell kommt nicht rechtzeitig (erster Download läuft noch)
            let r = PipelineSelfTest.Rig()
            let p = r.pipeline(local: nil)
            let out = await p.run(samples: samples, r.req())
            report("Nativ: Modell noch nicht da → Aufnahme gesichert",
                   out.kind == .sttFailed("Spracherkennung lädt noch") && r.audioKept, "\(out.kind)")
        }
        do {
            let r = PipelineSelfTest.Rig()
            let p = r.pipeline(local: ane)
            var ctx = DictationContext(bundleID: "x"); ctx.selectedText = "Auswahl"
            let out = await p.run(samples: samples, r.req(ctx: ctx, rewrite: true))
            report("Nativ: ohne Apple Intelligence ersetzt Umschreiben die Auswahl nie", out.kind == .rewriteUnavailable && r.pasted.isEmpty,
                   "\(out.kind)")
        }
        let state = AppState()
        state.sttReady = true
        state.modelsInternal = true
        let healthy = state.statusIsHealthy && !state.statusLine.contains("Dienst")
        state.sttReady = false
        state.modelDownloadProgress = 0.427
        let loading = !state.statusIsHealthy && state.recognitionText == "lädt … 42 %"
        report("Status: gesund ohne Dienst, Kopfzeile ohne „Dienst“, Download-Prozent sichtbar",
               healthy && loading, "\(state.recognitionText) / \(state.statusLine)")
    }

    private static func provisioning(_ report: (String, Bool, String) -> Void) async {
        // frische Instanz, ohne Netz: ohne Kandidaten und ohne Download-Erlaubnis nur ein sauberer Fehler
        let stt = LocalSTT()
        var message = ""
        do { try await stt.loadOrDownload(candidates: [], allowDownload: false) } catch { message = error.localizedDescription }
        let ready = await stt.isReady
        // vorhandene, aber kaputte Modelle: Fehler, auch mit Download-Erlaubnis nie still neu laden
        let broken = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tell-broken-\(UUID().uuidString)/parakeet-tdt-0.6b-v3")
        try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: broken.deletingLastPathComponent()) }
        let progress = ProgressRecorder()
        var brokenMessage = ""
        do {
            try await stt.loadOrDownload(candidates: [broken], allowDownload: true, onProgress: { progress.add($0) })
        } catch { brokenMessage = error.localizedDescription }
        report("Modell-Laden: ohne Modell kein Netz ohne Erlaubnis; kaputtes Modell wird gemeldet, nicht ersetzt",
               !ready && message.hasPrefix("Erkennungsmodell fehlt") && brokenMessage.hasPrefix("Erkennungsmodell fehlt")
               && progress.values.isEmpty, "\(message) | \(brokenMessage)")

        // abgebrochener Download: Marker nimmt den halben Ordner aus den Kandidaten, andere Modelle bleiben
        let target = broken, other = broken.deletingLastPathComponent().appendingPathComponent("parakeet-ultra")
        let before = LocalSTT.usableCandidates([other, target], target: target)
        try? Data().write(to: LocalSTT.downloadMarker(for: target))
        let during = LocalSTT.usableCandidates([other, target], target: target)
        report("Modell-Download: abgebrochen → halber Ordner wird weitergeladen statt geladen",
               before == [other, target] && during == [other]
               && LocalSTT.downloadMarker(for: target).lastPathComponent == ".parakeet-tdt-0.6b-v3.downloading",
               "\(during.map(\.lastPathComponent))")

        let seen = ProgressRecorder()
        let meter = ProgressMeter { seen.add($0) }
        [0, 0.5, 0.2, 0.5, -1, 0.501, 0.95, 0.4, 0.999, 2].forEach { meter.report($0) }
        report("Modell-Download: Fortschritt in 0…1, nie zurück, Kleinstschritte gedrosselt, 100 % kommt an",
               seen.values == [0, 0.5, 0.95, 0.999, 1], "\(seen.values)")
    }

    private static func surface(_ report: (String, Bool, String) -> Void) {
        let none = T3Bridge.isInstalled(appPaths: ["/gibt/es/nicht.app"], dbPath: "/gibt/es/nicht.sqlite")
        let app = T3Bridge.isInstalled(appPaths: ["/System/Applications"], dbPath: "/gibt/es/nicht.sqlite")
        let db = T3Bridge.isInstalled(appPaths: [], dbPath: "/System/Library/CoreServices/SystemVersion.plist")
        let state = AppState()
        state.previewT3Installed = false
        report("T3-Oberfläche: nur mit T3 Code (App oder Datenbank)", !none && app && db && !state.t3Installed
               && T3Bridge.appPaths.contains("/Applications/T3 Code (Nightly).app"), "")
        // Tell 5.1: es gibt keinen Daemon-Weg mehr; ein gespeichertes „daemon“ (Tell ≤ 5.0) lädt als „Automatisch“
        report("Politur-Wahl: nur noch Automatisch, Nur schnell, Apple Intelligence (kein „Lokaler Dienst“)",
               PolishEngine.allCases == [.auto, .fastOnly, .appleIntelligence] && PolishEngine(rawValue: "daemon") == nil,
               PolishEngine.allCases.map(\.rawValue).joined(separator: ", "))
    }

    private static func motion(_ report: (String, Bool, String) -> Void) {
        let m = DS.Motion.self
        let springs = [m.pillInSpring, m.pillMorphSpring, m.gentleSpring]
        report("Motion: Pille ab ≥ 0,94 (nie von 0), Federn ≤ 0,28 s, Exit < 0,2 s, Andocken < 0,3 s",
               m.pillHiddenScale.width >= 0.94 && m.pillHiddenScale.height >= 0.94 && m.pillHiddenScale.width < 1
               && springs.allSatisfy { $0.response <= 0.28 && $0.damping >= 0.85 && $0.damping <= 1 }
               && m.pillOutDuration < 0.2 && m.dockMaxDuration < 0.3
               && m.pillHiddenOffset == 8 && m.pillHiddenBlur == 2.5,
               "in \(m.pillInSpring.response), morph \(m.pillMorphSpring.response), gentle \(m.gentleSpring.response), out \(m.pillOutDuration)")
    }

    private static func updates(_ report: (String, Bool, String) -> Void) {
        let feed = "https://usetell.app/appcast.xml"
        let key = Data((0..<32).map(UInt8.init)).base64EncodedString()   // Form eines echten Schlüssels, keiner
        func info(_ feed: String?, _ key: String?) -> [String: Any] {
            var d: [String: Any] = [:]
            d["SUFeedURL"] = feed; d["SUPublicEDKey"] = key
            return d
        }
        let rejected: [(String, [String: Any]?)] = [
            ("kein Info.plist", nil), ("beides fehlt", info(nil, nil)), ("Feed fehlt", info(nil, key)),
            ("Schlüssel fehlt", info(feed, nil)), ("Schlüssel leer", info(feed, "")),
            ("http", info("http://usetell.app/appcast.xml", key)), ("ohne Host", info("https:///appcast.xml", key)),
            ("REPLACE", info(feed, "REPLACE_WITH_PUBLIC_KEY")), ("TODO", info(feed, "TODO")),
            ("kein Base64", info(feed, "kein schlüssel!")), ("falsche Länge", info(feed, Data(repeating: 1, count: 16).base64EncodedString())),
        ]
        let accepted = rejected.filter { AppUpdater.isFeedConfigured(info: $0.1) }.map(\.0)
        report("Updates: Feed gilt nur mit https und echtem Schlüssel (\(rejected.count) Gegenfälle)",
               accepted.isEmpty && AppUpdater.isFeedConfigured(info: info(feed, key)), accepted.joined(separator: ", "))

        let ok = info(feed, key)
        let app = "/Applications/Tell.app/Contents/MacOS/Tell"
        let live = AppUpdater()   // dieser Lauf ist --selftest: auch im öffentlichen Build darf nichts starten
        report("Updates: Sparkle startet nur beim normalen App-Start mit Feed, nie in CLI-Läufen",
               AppUpdater.shouldStart(info: ok, arguments: [app]) && !AppUpdater.shouldStart(info: ok, arguments: [app, "--selftest"])
               && !AppUpdater.shouldStart(info: ok, arguments: [app, "--render-public", "/x"])
               && !AppUpdater.shouldStart(info: [:], arguments: [app]) && !live.isAvailable && !live.canCheckForUpdates
               && !live.sparkleStarted && live.availableVersion == nil && live.checkTitle == "Nach Updates suchen …",
               "verfügbar: \(live.isAvailable), Sparkle gestartet: \(live.sparkleStarted)")

        // Sanfte Erinnerung: geplanter Fund zeigt nur den Hinweis, nur ein Klick des Nutzers holt Tell nach vorn
        let gentle = AppUpdater(previewAvailable: true)
        let idle = gentle.checkTitle
        let scheduledFront = gentle.updateFound(version: "5.1.3", userInitiated: false)
        let hint = gentle.checkTitle
        gentle.reminderDone()
        let cleared = gentle.availableVersion == nil && gentle.checkTitle == idle
        let clickedFront = gentle.updateFound(version: " 5.1.4 ", userInitiated: true)
        let trimmed = gentle.availableVersion == "5.1.4"
        let delegate = GentleReminders()
        delegate.owner = gentle
        let item = SUAppcastItem.empty()
        delegate.standardUserDriverDidReceiveUserAttention(forUpdate: item)
        let seenClears = gentle.availableVersion == nil
        gentle.updateFound(version: " ", userInitiated: false)
        let blankIgnored = gentle.availableVersion == nil
        gentle.updateFound(version: "5.1.5", userInitiated: false)
        delegate.standardUserDriverWillFinishUpdateSession()
        report("Updates: sanfte Erinnerung im Menü, Fokus nur nach Klick, Hinweis verschwindet nach Ansehen und Sitzungsende",
               idle == "Nach Updates suchen …" && hint == "Update verfügbar (5.1.3) …" && !scheduledFront && clickedFront
               && cleared && trimmed && seenClears && blankIgnored && gentle.availableVersion == nil
               && delegate.supportsGentleScheduledUpdateReminders
               && !delegate.standardUserDriverShouldHandleShowingScheduledUpdate(item, andInImmediateFocus: false)
               && delegate.standardUserDriverShouldHandleShowingScheduledUpdate(item, andInImmediateFocus: true)
               && !gentle.sparkleStarted,
               "„\(hint)“, Fokus geplant \(scheduledFront), Klick \(clickedFront)")

        report("Fußzeile: Version mit Build, ohne Bundle ehrlich beschriftet",
               AboutFooter.versionLine(info: ["CFBundleShortVersionString": "3.9.0", "CFBundleVersion": "19"]) == "Tell 3.9.0 (Build 19)"
               && AboutFooter.versionLine(info: nil) == "Tell (Entwicklungs-Build)", "")

        // Hot-Path-Speed-Verträge: vDSP Int16→Float bitidentisch, verlustfreier PNG-statt-TIFF-Snapshot, adaptiver DeliveryProbe-Takt
        let edgePCM: [Int16] = [.min, -12345, -1, 0, 1, 12345, .max]
        let floatsOK = LocalSTT.floats(edgePCM) == edgePCM.map { Float($0) / 32768 } && LocalSTT.floats([]).isEmpty
        let pb = NSPasteboard.withUniqueName()
        let imgItem = NSPasteboardItem()
        imgItem.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
        imgItem.setData(Data(repeating: 0xAA, count: 1024), forType: .tiff)
        pb.clearContents(); pb.writeObjects([imgItem])
        let snapPNG = PasteboardSnapshot(pb)
        let tiffOnlyItem = NSPasteboardItem()
        tiffOnlyItem.setData(Data([0x49, 0x49, 0x2A, 0x00]), forType: .tiff)
        pb.clearContents(); pb.writeObjects([tiffOnlyItem])
        let snapTIFFOnly = PasteboardSnapshot(pb)
        let pbOK = snapPNG.items.first?.map(\.type) == [.png] && snapTIFFOnly.items.first?.map(\.type) == [.tiff]
        let pollOK = (0..<5).map(DeliveryProbe.pollDelayMs(attempt:)) == [2, 4, 8, 15, 15]
        report("Hot-Path-Speed: vDSP bitidentisch, Pasteboard überspringt redundantes TIFF neben PNG, DeliveryProbe adaptiv (2→4→8→15 ms)",
               floatsOK && pbOK && pollOK,
               "floats \(floatsOK), pb \(pbOK), poll \(pollOK)")
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    var values: [Double] { lock.withLock { _values } }
    func add(_ v: Double) { lock.withLock { _values.append(v) } }
}
