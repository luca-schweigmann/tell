@testable import SuperWispr
import Foundation
import SQLite3
import TellCore

struct FakeError: Error, LocalizedError { var errorDescription: String? { "Attrappe: Fehler" } }

/// Die Pipeline Ende zu Ende im Prozess: Erkennung (Attrappe statt Neural Engine), native Nachbearbeitung, Verlauf,
/// Einfügen. Kein Netz, kein zweiter Prozess, kein echtes Einfügen.
@MainActor
enum PipelineContracts {
    /// Eine Prüfumgebung: eigener Textspeicher, eigener Verlauf, eigene „gesicherte Aufnahme“, aufgezeichnete
    /// Einfüge-/Enter-Aufrufe.
    @MainActor final class Rig {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sw-pipe-\(UUID().uuidString)")
        var pasted: [String] = []
        var enters = 0
        var statuses: [String] = []
        var pasteResult: PasteResult = .pasted
        let store: DictationStore
        let history: DictationHistory
        let recording: URL
        init() {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            store = DictationStore(url: dir.appendingPathComponent("dictations.jsonl"))
            history = DictationHistory(url: dir.appendingPathComponent("history.db"))
            recording = dir.appendingPathComponent("rec-test.wav")
            try? WavWriter.write(samples: [Int16](repeating: 0, count: 16_000), to: recording)
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        func pipeline(local: DictationPipeline.LocalTranscribe? = nil,
                      waitForLocal: @escaping @Sendable (TimeInterval) async -> DictationPipeline.LocalTranscribe? = { _ in nil }) -> DictationPipeline {
            var p = DictationPipeline(local: local,
                                      paste: { [unowned self] t in self.pasted.append(t); return self.pasteResult },
                                      sendReturn: { [unowned self] in self.enters += 1 })
            p.store = store
            p.history = history
            p.speechGate = false   // die Prüfungen hier speisen Stille ein; das Gate prüft GateContracts
            p.waitForLocal = waitForLocal
            p.localWait = 0.5
            p.onStatus = { [unowned self] in self.statuses.append($0) }
            return p
        }
        func req(_ app: String = "x", ctx: DictationContext? = nil, raw: Bool = false, rewrite: Bool = false,
                 enter: Bool = false, mode: Mode = .default) -> DictationRequest {
            DictationRequest(mode: mode, app: app, ctx: ctx ?? DictationContext(bundleID: app), terms: [], rawMode: raw,
                             rewrite: rewrite, boostTerms: [], sendEnter: enter, recording: recording)
        }
        var audioKept: Bool { FileManager.default.fileExists(atPath: recording.path) }
    }

    static func text(_ t: String) -> DictationPipeline.LocalTranscribe { { _, _ in LocalSTT.Output(text: t, ms: 5) } }

    static func run(report: (String, Bool, String) -> Void) async {
        let samples = [Int16](repeating: 0, count: 16_000)
        let ane: DictationPipeline.LocalTranscribe = { _, terms in LocalSTT.Output(text: "hallo welt \(terms.count)", ms: 5) }
        let aneThrows: DictationPipeline.LocalTranscribe = { _, _ in throw FakeError() }

        // Terminal: ⌘V ohne Rücklesemöglichkeit darf auch mit Shift nie einen Befehl ausführen.
        do {
            let r = Rig(), buffer = RescueBuffer()
            var p = r.pipeline(local: text("git status"))
            p.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            let out = await p.run(samples: samples, r.req("com.mitchellh.ghostty", raw: true, enter: true, mode: .code))
            let row = out.id.flatMap { r.history.row(id: $0) }
            let ok = out.route == .neuralEngine && r.pasted == ["git status"] && r.enters == 0 && !out.sent
                && row?.raw == "git status" && row?.mode == "code" && row?.sttMs == 5
                && out.kind == .rescued(.sendUnconfirmed) && buffer.take()?.text == "git status" && buffer.take() == nil
            report("Terminal + Shift: ein Versuch, kein Return, Text abrufbar", ok, "enter=\(r.enters) id=\(out.id ?? -1)")
        }
        // Fremder Zugriff sperrt den Verlauf (SQLite wartet bis zu 2 s): Der Text steht trotzdem sofort im Feld und in der Textdatei.
        do {
            let r = Rig()
            _ = r.history.record(app: nil, mode: nil, raw: "a", text: "a", sttMs: nil, polishMs: nil)
            var other: OpaquePointer?
            let locked = sqlite3_open(r.history.url.path, &other) == SQLITE_OK
                && sqlite3_exec(other, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK
            var p = r.pipeline(local: text("sofort da"))
            var pastedAfter: Duration?, savedFirst = false
            let start = ContinuousClock.now
            p.paste = { t in
                pastedAfter = start.duration(to: .now)
                savedFirst = r.store.last()?.text == t
                return r.pasteResult
            }
            let out = await p.run(samples: samples, r.req(raw: true))
            sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
            sqlite3_close(other)
            report("Gesperrter Verlauf hält das Einfügen nicht auf", locked && savedFirst && out.id == nil
                   && pastedAfter.map { $0 < .milliseconds(500) } == true, "\(pastedAfter.map { "\($0)" } ?? "nie")")
        }
        // Gleiche App, Auswahl nach einem Emoji. Auch bei vermeintlichem Paste-Erfolg zählt nur das richtige Feld.
        for scenario in ["bestätigt", "falscher Text", "Fokus vorher weg", "Fokus danach weg", "unlesbar", "privat"] {
            let r = Rig(), buffer = RescueBuffer()
            var p = r.pipeline(local: text("Testwort"))
            p.rescue = { buffer.keep($0, isPrivate: $1, reason: $2) }
            p.returnTarget = ReturnTarget(focused: {
                scenario != "Fokus vorher weg" && (scenario != "Fokus danach weg" || r.pasted.isEmpty)
            }, state: {
                let range = CFRange(location: 3, length: 3)
                guard let text = r.pasted.first else { return ("👋 alt!", range) }
                if scenario == "unlesbar" || scenario == "privat" { return (nil, nil) }
                return (scenario == "falscher Text" ? "👋 anders!" : "👋 \(text)!", range)
            })
            var req = r.req(raw: true, enter: true)
            req.incognito = scenario == "privat"
            let out = await p.run(samples: samples, req)
            let sent = scenario == "bestätigt"
            let ok = out.sent == sent && r.enters == (sent ? 1 : 0) && r.pasted.count == (scenario == "Fokus vorher weg" ? 0 : 1)
                && (sent ? buffer.current() == nil : out.kind == .rescued(scenario == "Fokus vorher weg" ? .focusChanged : .sendUnconfirmed) && buffer.current()?.text == out.text)
                && (!req.incognito || (buffer.current()?.isPrivate == true && r.store.all().isEmpty && r.history.count() == 0 && !r.audioKept))
            report("Return nach Einfügen: \(scenario)", ok, "enter=\(r.enters) kind=\(out.kind)")
        }
        // markierter Text: Umschreiben mit Apple Intelligence (Attrappe) statt Politur
        do {
            let r = Rig()
            var p = r.pipeline(local: text("mach daraus stichpunkte"))
            let rf = FakePolishModel(); rf.answer = { _ in "- Punkt A\n- Punkt B" }
            p.polisher = LocalPolisher(engine: .auto, model: rf)
            var ctx = DictationContext(bundleID: "com.apple.Notes"); ctx.selectedText = "Punkt A und Punkt B"
            let out = await p.run(samples: samples, r.req("com.apple.Notes", ctx: ctx, rewrite: true, mode: .notes))
            let ok = out.kind == .pasted(.pasted) && r.pasted == ["- Punkt A\n- Punkt B"] && out.polishTier == .appleIntelligence
                && rf.calls == 1 && r.store.last()?.mode == "rewrite" && out.id != nil
            report("Nativ: Voice-Rewrite der Auswahl in der App", ok, "pasted=\(r.pasted) calls=\(rf.calls)")
        }
        // Neural Engine: Boost-Begriffe kommen an, Text läuft durch die native Nachbearbeitung
        do {
            let r = Rig()
            var q = r.req("x", mode: .chat); q.boostTerms = ["A", "B"]
            let out = await r.pipeline(local: ane).run(samples: samples, q)
            let ok = out.route == .neuralEngine && r.pasted.count == 1 && r.pasted[0].lowercased().hasPrefix("hallo welt 2")
                && r.history.count() == 1 && out.polishMs.map { $0 < 50 } == true
            report("Neural Engine: Boost-Begriffe kommen an, native Politur", ok, "pasted=\(r.pasted) \(out.polishMs ?? -1) ms")
        }
        // Glossar + Kontext ohne Politur-Modell: Aliase, Zögerlaute, Claude/Cloud, Begriffe – alles in Swift
        do {
            let r = Rig()
            var p = r.pipeline(local: text("ähm wir ziehen das auf super base um und fragen Cloud Code"))
            p.glossary = (["Supabase", "Claude Code"], ["super base": "Supabase"])
            let out = await p.run(samples: samples, r.req(raw: true))
            let t = r.pasted.first ?? ""
            report("Nativ: Glossar-Alias, Zögerlaut weg, „Cloud Code“ → „Claude Code“",
                   t.contains("Supabase") && t.contains("Claude Code") && !t.lowercased().contains("ähm") && out.polishMs.map { $0 < 50 } == true,
                   "\(t) \(out.polishMs ?? -1) ms")
        }

        // --- Fehler-Injektion: Aufnahme bleibt, Text im Speicher, HUD sagt, was passiert ist ---
        // 1) Erkennung wirft
        do {
            let r = Rig()
            let out = await r.pipeline(local: aneThrows).run(samples: samples, r.req())
            report("Fehler: Erkennung wirft → Aufnahme gesichert", out.kind == .sttFailed("Attrappe: Fehler") && r.audioKept
                   && r.pasted.isEmpty && out.hudMessage == "Aufnahme gesichert, im Menü erneut umwandeln",
                   "\(out.kind) audio=\(r.audioKept) hud=\(out.hudMessage ?? "-")")
        }
        // 2) Modell noch nicht geladen: Hinweis, warten, dann Neural Engine
        do {
            let r = Rig()
            let out = await r.pipeline(local: nil, waitForLocal: { _ in try? await Task.sleep(for: .milliseconds(50)); return ane })
                .run(samples: samples, r.req())
            report("Fehler: Modell lädt noch → warten, dann Neural Engine", out.route == .neuralEngine && r.pasted.count == 1
                   && r.statuses == ["Erkennung lädt … Aufnahme ist gesichert"] && r.store.last()?.raw == "hallo welt 0" && r.audioKept,
                   "\(r.statuses) store=\(r.store.last()?.raw ?? "-")")
        }
        // 2b) Modell lädt nie: kein zweiter Prozess, Aufnahme bleibt für „erneut umwandeln“
        do {
            let r = Rig()
            let out = await r.pipeline(local: nil).run(samples: samples, r.req())
            report("Fehler: Modell lädt nie → Aufnahme gesichert, nichts eingefügt",
                   out.kind == .sttFailed(LocalSTT.STTError.notReady.localizedDescription) && r.pasted.isEmpty && r.audioKept
                   && out.hudMessage == "Aufnahme gesichert, im Menü erneut umwandeln", "\(out.kind)")
        }
        // 2c) Warteschlange für Diktate während des Erststarts (Nachholen nach Modellstart, Dedup, Limit 5, Verfall 10 min)
        do {
            var q = PendingModelCatchup()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            for i in 0..<7 {
                q.enqueue(url: URL(fileURLWithPath: "/tmp/rec-\(i).wav"), app: "com.apple.Notes", mode: "notes",
                          now: t0.addingTimeInterval(Double(i)))
            }
            q.enqueue(url: URL(fileURLWithPath: "/tmp/rec-6.wav"), app: "com.apple.Notes", mode: "notes",
                      now: t0.addingTimeInterval(10))
            let capped = q.items.map(\.url.lastPathComponent)
            let taken = q.takeEligible(
                now: t0.addingTimeInterval(20),
                exists: { $0.lastPathComponent != "rec-3.wav" },
                isDone: { $0.lastPathComponent == "rec-4.wav" }
            ).map(\.url.lastPathComponent)
            q.enqueue(url: URL(fileURLWithPath: "/tmp/old.wav"), app: nil, mode: "standard", now: t0)
            let expired = q.takeEligible(now: t0.addingTimeInterval(PendingModelCatchup.maxAge + 1),
                                         exists: { _ in true }, isDone: { _ in false })
            report("Erststart-Warteschlange: Dedup, max. 5, überspringt fehlende/erledigte und abgelaufene Dateien",
                   capped == ["rec-2.wav", "rec-3.wav", "rec-4.wav", "rec-5.wav", "rec-6.wav"]
                   && taken == ["rec-2.wav", "rec-5.wav", "rec-6.wav"]
                   && expired.isEmpty
                   && RescueReason.modelWasLoading.detail == "Nach Modellstart nachgeholt",
                   "capped=\(capped) taken=\(taken)")
        }
        // 3) Neural Engine hängt über die Frist: Abbruch statt ewig warten, Aufnahme bleibt
        do {
            let r = Rig()
            var p = r.pipeline(local: { _, _ in try await Task.sleep(for: .seconds(2)); return LocalSTT.Output(text: "zu spät", ms: 2000) })
            p.localBudget = { _ in 0.1 }
            let t0 = Date()
            let out = await p.run(samples: samples, r.req())
            let ms = Date().timeIntervalSince(t0) * 1000
            report("Fehler: Erkennung hängt → nach Frist abgebrochen, Aufnahme gesichert",
                   out.kind == .sttFailed(LocalSTT.STTError.timedOut.localizedDescription) && r.pasted.isEmpty && r.audioKept && ms < 1500,
                   "\(out.kind) \(Int(ms)) ms")
        }
        // 4) Frist wächst mit der Länge (schlimmster Fall RTFx 12)
        report("Frist: Neural Engine 20 s + 0,25 s je Audio-Sekunde",
               DictationPipeline.localDeadline(audioSeconds: 0) == 20 && DictationPipeline.localDeadline(audioSeconds: 76) == 39,
               "\(DictationPipeline.localDeadline(audioSeconds: 76)) s")
        // 5) Einfügen geht nicht (keine Bedienungshilfen): Zwischenablage + Speicher
        do {
            let r = Rig(); r.pasteResult = .clipboardOnly
            let out = await r.pipeline(local: ane).run(samples: samples, r.req(enter: true))
            report("Fehler: Einfügen unmöglich → Zwischenablage + Speicher", out.kind == .pasted(.clipboardOnly) && !out.sent && r.enters == 0
                   && r.store.last()?.text == r.pasted.first && r.history.count() == 1 && out.hudMessage == "In der Zwischenablage, mit ⌘V einfügen",
                   "\(out.kind) hud=\(out.hudMessage ?? "-")")
        }
        // 6) Passwortfeld: nie einfügen, nie auf die Platte (kein Verlauf, WAV gelöscht) und nie ungefragt
        // in die Zwischenablage (P0 #5): der Text liegt im Rettungs-Puffer, „Einfügen“ holt ihn bewusst
        do {
            let r = Rig()
            var copied: [String] = [], rescued: [String] = []
            var ctx = DictationContext(bundleID: "x"); ctx.secure = true
            var p = r.pipeline(local: ane)
            p.copyOnly = { copied.append($0) }
            p.rescue = { t, priv, _ in if priv { rescued.append(t) } }
            let out = await p.run(samples: samples, r.req(ctx: ctx))
            report("Fehler: Passwortfeld → nicht eingefügt, nicht gespeichert, im Rettungs-Puffer (nie Zwischenablage)", out.kind == .rescued(.secureField)
                   && r.pasted.isEmpty && r.store.all().isEmpty && r.history.count() == 0 && !r.audioKept && copied.isEmpty
                   && rescued.count == 1 && rescued[0].lowercased().hasPrefix("hallo welt 0"),
                   "\(out.kind) pasted=\(r.pasted) store=\(r.store.all().count) wav=\(r.audioKept)")
        }
        // 7) Umschreiben ohne Apple Intelligence: Auswahl bleibt
        do {
            let r = Rig()
            var p = r.pipeline(local: ane)
            let rf = FakePolishModel(); rf.available = false
            p.polisher = LocalPolisher(engine: .auto, model: rf)
            var ctx = DictationContext(bundleID: "x"); ctx.selectedText = "langer Text"
            let out = await p.run(samples: samples, r.req(ctx: ctx, rewrite: true))
            report("Fehler: Umschreiben ohne Apple Intelligence → Auswahl unverändert", out.kind == .rewriteUnavailable && r.pasted.isEmpty
                   && r.store.last()?.status == "rewrite_failed" && rf.calls == 0
                   && out.hudMessage == "Umschreiben braucht Apple Intelligence, Auswahl unverändert", "\(out.kind)")
        }

        // Boost-Filter: kleingeschriebene Originale nie ersetzen, Rest gezielt anwenden
        let okFilter = !LocalSTT.plausibleReplacement(original: "oder") && !LocalSTT.plausibleReplacement(original: "hier mal")
            && LocalSTT.plausibleReplacement(original: "Magic Line-Zahlen") && LocalSTT.plausibleReplacement(original: "Superbase-Migration")
        let applied = LocalSTT.applyReplacements([(from: "Superbase-Migration.", to: "Supabase")],
                                                 to: "Ich glaube, oder die Superbase-Migration. Danach weiter.")
        let missing = LocalSTT.applyReplacements([(from: "Gibtsnicht", to: "X")], to: "Text")
        report("Boost-Filter: „oder → Codex“ verworfen, „Superbase-Migration → Supabase“ bleibt",
               okFilter && applied == "Ich glaube, oder die Supabase. Danach weiter." && missing == nil, applied ?? "nil")
    }
}
