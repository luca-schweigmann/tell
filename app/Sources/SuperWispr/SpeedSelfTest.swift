import Foundation
import TellCore

/// Prüfungen für die Latenz-Hebel (ohne Modell, ohne Mikrofon): Sprechende-Erkennung, adaptiver Nachlauf,
/// spekulative Vor-Erkennung inklusive Abbruch bei Weitersprechen, Phasen-Uhr, paralleles Datei-Abschließen,
/// Korrektur-Regel, Politur-Frist und Leerlauf ohne Dauer-Takt.
@MainActor
enum SpeedSelfTest {
    typealias Report = (String, Bool, String) -> Void

    /// Synthetisches Audio: Rauschen bei −60 dBFS, „Sprache“ = 220-Hz-Ton bei −20 dBFS (oder `speechDb`)
    nonisolated static func audio(_ parts: [(ms: Int, speech: Bool)], speechDb: Float = -20, seed: UInt64 = 7) -> [Int16] {
        var rng = seed
        func noise() -> Float {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: rng >> 11) % 2001 - 1000) / 1000
        }
        let floorAmp = powf(10, -60 / 20) * 1.7, speechAmp = powf(10, speechDb / 20) * 1.41
        var out: [Int16] = []
        var phase: Float = 0
        for p in parts {
            for _ in 0..<(p.ms * 16) {
                var v = noise() * floorAmp
                if p.speech { v += sinf(phase) * speechAmp; phase += 2 * .pi * 220 / 16_000 }
                out.append(Int16(max(-32767, min(32767, v * 32767))))
            }
        }
        return out
    }

    static func run(report: Report) async {
        activity(report)
        policy(report)
        await speculation(report)
        clockAndTrace(report)
        await pipelineSpeculated(report)
        correctionRule(report)
        await polishBudget(report)
        idle(report)
    }

    static func activity(_ report: Report) {
        let a = SpeechActivity(audio([(400, false), (800, true), (300, false)]))
        let trail = a.trailingSilenceFrames()
        report("Sprechende: 300 ms Stille nach Sprache erkannt (Schwelle Grundrauschen + 10 dB)", (29...31).contains(trail)
               && a.hasAnySpeech && !a.hasSpeech(fromSample: 1200 * 16) && a.hasSpeech(fromSample: 1100 * 16), "\(trail) Rahmen")

        let silentEnd = audio([(300, false), (900, true), (300, false)])
        let speechEnd = audio([(300, false), (900, true), (60, false)])
        let shortPause = audio([(300, false), (900, true), (150, false)])
        let quietEnd = audio([(300, false), (900, true), (100, false)]) + audio([(80, true)], speechDb: -48, seed: 9)
        report("Adaptiver Nachlauf: ≥ 250 ms Stille → 0 ms; Sprache am Ende oder nur 150 ms Pause → 35 ms (bitgleich zu vorher)",
               !SpeechActivity.needsTail(silentEnd[...]) && SpeechActivity.needsTail(speechEnd[...])
               && SpeechActivity.needsTail(shortPause[...]), "")
        // leise Silbe am Ende (−48 dBFS, unter der normalen, über der strengen Schwelle): Nachlauf bleibt
        let q = SpeechActivity(quietEnd)
        let quietLate = audio([(300, false), (900, true), (300, false)]) + audio([(80, true)], speechDb: -48, seed: 9) + audio([(300, false)], seed: 5)
        let qCut = SpeechActivity(quietLate).cut() ?? 0
        report("Adaptiver Nachlauf: leise Endsilbe zählt als Sprache (strenge Schwelle −6 dB)", SpeechActivity.needsTail(quietEnd[...])
               && qCut >= 1580 * 16
               && q.trailingSilenceFrames() > 10 && q.trailingSilenceFrames(strict: true) < 10,
               "normal \(q.trailingSilenceFrames()) / streng \(q.trailingSilenceFrames(strict: true)) Rahmen, Schnitt \(qCut / 16) ms")
    }

    static func policy(_ report: Report) {
        let short = SpeechActivity(audio([(100, false), (200, true), (300, false)]))       // 0,6 s, aber erst 0,2 s Sprache
        let tooShort = SpeechActivity(audio([(100, true), (300, false)]))                 // 0,4 s < 0,5 s
        let early = SpeechActivity(audio([(300, false), (900, true), (200, false)]))       // erst 200 ms Stille
        let ready = SpeechActivity(audio([(300, false), (900, true), (260, false)]))
        let noSpeech = SpeechActivity(audio([(1500, false)]))
        let long = SpeechActivity(audio([(25_500, true), (300, false)]))
        report("Vor-Erkennung: Start erst nach 250 ms Stille, ab 0,5 s Audio, nie ohne Sprache, nie über 25 s",
               SpeculationPolicy.start(ready, now: 2, lastStart: nil) != nil && SpeculationPolicy.start(short, now: 2, lastStart: nil) != nil
               && SpeculationPolicy.start(tooShort, now: 2, lastStart: nil) == nil
               && SpeculationPolicy.start(early, now: 2, lastStart: nil) == nil
               && SpeculationPolicy.start(noSpeech, now: 2, lastStart: nil) == nil
               && SpeculationPolicy.start(long, now: 30, lastStart: nil) == nil, "")
        report("Vor-Erkennung: höchstens ein Lauf je 1,5 s", SpeculationPolicy.start(ready, now: 2, lastStart: 1) == nil
               && SpeculationPolicy.start(ready, now: 2.6, lastStart: 1) != nil, "")
        // Schnitt = letzter Sprach-Rahmen + 250 ms, egal wie viel Stille danach kommt (gleicher Aufruf wie regulär)
        let c1 = SpeechActivity(audio([(300, false), (900, true), (260, false)])).cut()
        let c2 = SpeechActivity(audio([(300, false), (900, true), (900, false)])).cut()
        report("Stille-Schnitt: fest bei Sprechende + 250 ms, unabhängig von der Stille danach", c1 != nil && c1 == c2
               && abs((c1 ?? 0) - 1450 * 16) <= 2 * 160, "\(c1 ?? -1) / \(c2 ?? -1)")

        // Cohere Metal 4 Profil: engeres Stille-Fenster (100 ms) & schnellerer Takt (40 ms), Parakeet bleibt 250 ms / 100 ms
        let metalProfile = SpeculationProfile.forBackend(.metal)
        let stdProfile = SpeculationProfile.forBackend(nil)
        let coherePause = SpeechActivity(audio([(300, false), (900, true), (120, false)]))
        report("Cohere-Vor-Erkennung: Metal 4 greift ab \(metalProfile.pauseFrames * 10) ms (Takt \(metalProfile.pollMs) ms), Parakeet unverändert bei 250 ms",
               metalProfile == .cohereMetal && stdProfile == .standard
               && SpeculationPolicy.start(coherePause, now: 2, lastStart: nil, profile: metalProfile) != nil
               && SpeculationPolicy.start(coherePause, now: 2, lastStart: nil, profile: stdProfile) == nil
               && SpeculationPolicy.start(coherePause, now: 2, lastStart: 1.5, profile: metalProfile) != nil
               && SpeculationPolicy.start(coherePause, now: 2, lastStart: 1.8, profile: metalProfile) == nil, "")
    }

    /// Fake-Erkennung: zählt Aufrufe, liefert die Länge als Text, optional verzögert
    final class FakeSTT: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(n: Int, terms: [String])] = []
        var delayMs = 0
        var calls: [(n: Int, terms: [String])] { lock.withLock { _calls } }
        func run(_ pcm: [Int16], _ terms: [String]) async throws -> LocalSTT.Output {
            lock.withLock { _calls.append((pcm.count, terms)) }
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            return LocalSTT.Output(text: "Vorab \(pcm.count).", ms: Double(delayMs))
        }
    }

    /// Treibt `SpeculativeASR` wie die App: Audio wächst, `tick()` alle 100 ms (simuliert, ohne Schlaf)
    static func drive(_ pcm: [Int16], fake: FakeSTT, terms: [String] = [], until end: Int? = nil,
                      settle: Bool = true) async -> (SpeculativeASR, Int) {
        let box = Box()
        var t = 0.0
        let spec = SpeculativeASR(read: { off in off < box.have ? Array(pcm[off..<box.have]) : [] }, ready: { true },
                                  transcribe: { try await fake.run($0, $1) }, clock: { t })
        spec.boostTerms = terms
        let stop = end ?? pcm.count
        while box.have < stop {
            box.have = min(stop, box.have + 1600)
            t = Double(box.have) / 16_000
            await spec.tick()
            if settle { for _ in 0..<5 { await Task.yield() } }
        }
        return (spec, stop)
    }
    final class Box { var have = 0 }

    static func speculation(_ report: Report) async {
        // a) Pause am Ende, Taste kurz danach los: ein Lauf, Treffer, keine zweite Erkennung
        let a = audio([(300, false), (1200, true), (500, false)])
        let fa = FakeSTT()
        let (sa, _) = await drive(a, fake: fa)
        let hitA = await sa.take(final: a, terms: [])
        report("Vor-Erkennung: stilles Ende → Treffer, genau ein Lauf, Text steht beim Loslassen fest",
               hitA != nil && fa.calls.count == 1 && sa.runs == 1 && hitA?.output.text == "Vorab \(fa.calls.first?.n ?? -1).",
               "Läufe \(fa.calls.count), Treffer \(hitA != nil)")

        // b) Pause, Lauf startet, Luca spricht weiter: Ergebnis verworfen, beim Loslassen normaler Weg
        let b = audio([(300, false), (1000, true), (400, false), (800, true), (100, false)])
        let fb = FakeSTT()
        let (sb, _) = await drive(b, fake: fb)
        let hitB = await sb.take(final: b, terms: [])
        report("Vor-Erkennung: Weitersprechen nach der Pause → Ergebnis verworfen, Fehlschuss (normaler Einzeldurchgang)",
               hitB == nil && fb.calls.count == 1 && sb.discarded == 1, "Läufe \(fb.calls.count), verworfen \(sb.discarded)")

        // c) zwei Pausen: zweiter Lauf über alles, Treffer mit dem neuen, vollständigen Audio
        // zweite Pause 1,6 s nach dem ersten Lauf (Bremse 1,5 s)
        let c = audio([(300, false), (900, true), (400, false), (900, true), (600, false)])
        let fc = FakeSTT()
        let (sc, _) = await drive(c, fake: fc)
        let hitC = await sc.take(final: c, terms: [])
        report("Vor-Erkennung: zweite Pause → neuer Lauf auf dem ganzen Audio, Treffer deckt alles ab",
               hitC != nil && fc.calls.count == 2 && (hitC?.samples ?? 0) > 2400 * 16 && sc.discarded == 1,
               "Läufe \(fc.calls.map(\.n)), Treffer bis \(hitC?.samples ?? 0)")

        // d) Laufender Lauf beim Loslassen (Stille dahinter): abwarten, Treffer
        let fd = FakeSTT(); fd.delayMs = 120
        let (sd, _) = await drive(a, fake: fd, settle: false)
        let t0 = Date()
        let hitD = await sd.take(final: a, terms: [])
        let waited = Date().timeIntervalSince(t0) * 1000
        report("Vor-Erkennung: Lauf noch unterwegs beim Loslassen → abwarten, Treffer", hitD != nil && fd.calls.count == 1 && waited < 400,
               String(format: "%.0f ms gewartet", waited))

        // e) Kontext änderte die Boost-Begriffe nach dem Lauf: Ergebnis zählt nicht
        let fe = FakeSTT()
        let (se, _) = await drive(a, fake: fe, terms: ["Supabase"])
        let hitE = await se.take(final: a, terms: ["Supabase", "TrailMap"])
        report("Vor-Erkennung: andere Boost-Begriffe beim Loslassen → kein Treffer", hitE == nil && fe.calls.first?.terms == ["Supabase"], "")

        // f) leise Silbe nach der Pause (unter der normalen, über der strengen Schwelle): kein Treffer
        let f = audio([(300, false), (1200, true), (400, false)]) + audio([(120, true)], speechDb: -48, seed: 3) + audio([(60, false)], seed: 4)
        let ff = FakeSTT()
        let (sf, _) = await drive(f, fake: ff)
        let hitF = await sf.take(final: f, terms: [])
        report("Vor-Erkennung: leise Silbe nach dem Lauf → strenge Prüfung, Fehlschuss statt Textverlust", hitF == nil && ff.calls.count == 1, "")

        // g) Abbruch (Esc): kein Ergebnis mehr
        let fg = FakeSTT()
        let (sg, _) = await drive(a, fake: fg)
        sg.cancel()
        let hitG = await sg.take(final: a, terms: [])
        report("Vor-Erkennung: Abbruch verwirft das Ergebnis", hitG == nil, "")
    }

    static func clockAndTrace(_ report: Report) {
        let c = PhaseClock(keyUp: 100)
        c.mark(.main, at: 100.004); c.mark(.audioStop, at: 100.005); c.mark(.sttStart, at: 100.006)
        c.mark(.sttDone, at: 100.080); c.mark(.sttDone, at: 100.500)   // erster zählt
        c.mark(.polishDone, at: 100.082); c.mark(.inserted, at: 100.090)
        var t = LatencyLog.Trace(ts: 1, audio_s: 3.2, after_keyup_ms: 90, stt_ms: 74, polish_ms: 2, mode: "chat", raw: false,
                                 context: true, stt: "ane", streaming: false, stream_chunks: 0, stream_tail_ms: nil, mic: nil,
                                 context_terms: 0, snapped: nil)
        let plain = LatencyLog.line(t)
        t.apply(c); t.spec_hit = true; t.spec_runs = 1; t.tail_ms = 0
        let obj = (try? JSONSerialization.jsonObject(with: Data(LatencyLog.line(t).utf8))) as? [String: Any] ?? [:]
        let phases = ["tap_main_ms", "audio_stop_ms", "stt_start_ms", "stt_done_ms", "polish_done_ms", "inserted_ms"]
        let vals = phases.compactMap { obj[$0] as? Int }
        report("Phasen-Uhr: keyUp → audioStop → sttStart → sttDone → polishDone → inserted ab Tap-Zeitstempel, erster Wert zählt",
               vals == [4, 5, 6, 80, 82, 90] && obj["spec_hit"] as? Bool == true && obj["tail_ms"] as? Int == 0
               && !plain.contains("stt_done_ms") && !plain.contains("spec_hit"), "\(vals)")
        let now = ProcessInfo.processInfo.systemUptime
        let live = PhaseClock(keyUp: now - 0.012)
        report("Phasen-Uhr: Loslassen im Tap-Thread zählt mit (Main-Thread-Wartezeit sichtbar)", (11...40).contains(live.elapsedMs)
               && abs(live.keyUpDate.timeIntervalSinceNow + 0.012) < 0.02, "\(live.elapsedMs) ms")
    }

    /// Pipeline mit Vor-Erkennung: keine zweite Erkennung, Wortzeiten bleiben (Ausdruck), Phasen in Reihenfolge;
    /// paralleles Abschließen: private Diktate löschen die WAV erst, wenn sie fertig ist.
    static func pipelineSpeculated(_ report: Report) async {
        let r = PipelineSelfTest.Rig()
        let calls = FakeSTT()
        var p = r.pipeline(local: { pcm, terms in try await calls.run(pcm, terms) })
        let clock = PhaseClock()
        // `.default`: das Kontext-Chamäleon (Chat ohne Schlusspunkt) ist eigener Test, hier zählt nur die Vor-Erkennung
        var req = DictationRequest(mode: .default, app: nil, ctx: DictationContext(), terms: [], rawMode: true, rewrite: false,
                                   boostTerms: [], sendEnter: false, recording: r.recording)
        req.clock = clock
        var spec = LocalSTT.Output(text: "Schon fertig.", ms: 70)
        spec.tokens = [(start: 0.1, end: 0.4, conf: 0.95)]; spec.pieces = [" Schon"]
        let out = await p.run(samples: [Int16](repeating: 0, count: 16_000), req, speculated: spec)
        let order = [PhaseClock.Phase.sttStart, .sttDone, .polishDone, .inserted].compactMap { clock.ms($0) }
        report("Pipeline: Vor-Erkennung → eingefügt ohne zweite Erkennung, Phasen in Reihenfolge",
               r.pasted == ["Schon fertig."] && calls.calls.isEmpty && order.count == 4 && order == order.sorted(),
               "\(r.pasted) Phasen \(order)")
        let empty = await p.run(samples: [Int16](repeating: 0, count: 16_000), req, speculated: LocalSTT.Output(text: " ", ms: 0))
        report("Pipeline: leere Vor-Erkennung → normaler Einzeldurchgang", calls.calls.count == 1 && empty.kind == .pasted(.pasted), "")

        // privat + WAV wird noch abgeschlossen: Löschen wartet auf das Abschließen (sonst bliebe die fertige Datei liegen)
        let r2 = PipelineSelfTest.Rig()
        let part = r2.dir.appendingPathComponent("rec-late.wav.part")
        let final = part.deletingPathExtension()
        try? WavWriter.write(samples: [Int16](repeating: 0, count: 1600), to: part)
        let finalizing = Task.detached { () -> URL? in
            try? await Task.sleep(for: .milliseconds(60))
            return RecordingStore.finalizePart(part)
        }
        var p2 = r2.pipeline(local: { pcm, terms in try await calls.run(pcm, terms) })
        p2.recordingFinalized = { _ = await finalizing.value }
        var req2 = req; req2.recording = final; req2.incognito = true; req2.clock = nil
        _ = await p2.run(samples: [Int16](repeating: 0, count: 16_000), req2, speculated: spec)
        report("Paralleles Abschließen: privates Diktat löscht die WAV erst nach dem Abschließen (nichts bleibt liegen)",
               !FileManager.default.fileExists(atPath: final.path) && !FileManager.default.fileExists(atPath: part.path), "")

        // nicht privat: Datei ist nach dem Abschließen vollständig da (kein Audio-Verlust durch das Parallelisieren)
        let dir = r2.dir.appendingPathComponent("spool", isDirectory: true)
        if let sp = try? RecordingSpool(directory: dir) {
            let pcm = audio([(500, true)])
            sp.append(pcm)
            let expected = sp.partURL.deletingPathExtension()
            let t = Task.detached(priority: .utility) { sp.finalize() }
            let url = await t.value
            let back = (try? WavReader.read16kMono(expected.path)) ?? []
            report("Paralleles Abschließen: WAV vollständig, erwarteter Name stimmt", url == expected && back == pcm,
                   "\(back.count)/\(pcm.count) Samples")
        } else { report("Paralleles Abschließen: Spool anlegen", false, "") }
    }

    static func correctionRule(_ report: Report) {
        let R = SelfCorrectionRule.self
        let cases: [(String, String?)] = [
            ("Wir treffen uns morgen um 14 Uhr, nein warte, um 15 Uhr im Studio.", "Wir treffen uns morgen um 15 Uhr im Studio."),
            ("Können wir das am Dienstag, nein warte, am Mittwoch machen?", "Können wir das am Mittwoch machen?"),
            ("Schick mir bis Freitag die Zahlen für Q3, nein Q4, von Generation AI.", "Schick mir bis Freitag die Zahlen für Q4, von Generation AI."),
            ("Das kostet 40 Euro, nee 45 Euro im Monat.", "Das kostet 45 Euro im Monat."),
            ("Der Termin ist um 9:30, nein 10:00.", "Der Termin ist um 10:00."),
            ("Bitte lade Supabase, nein Vercel neu.", "Bitte lade Vercel neu."),
            // nicht eindeutig oder gar keine Korrektur → nil (Modell oder Rohtext)
            ("Das kostet 40 Euro, nee 45 im Monat.", nil),
            ("Um 14 Uhr nein 15.", nil),
            ("Kommst du mit? Nein, ich bleibe hier.", nil),
            ("Am Dienstag, nein warte, lieber am Mittwoch.", nil),
            ("Wir sehen uns um 14 Uhr.", nil),
            ("Um 14 Uhr, nein 15 Uhr, nein warte, das geht nicht.", nil),
        ]
        var wrong: [String] = []
        for (raw, want) in cases {
            let got = R.resolve(raw, names: ["Supabase", "Vercel", "Generation AI"])
            if got != want { wrong.append("„\(raw)“ → \(got ?? "nil")") }
        }
        report("Korrektur-Regel: „X, nein (warte) Y“ gleichen Typs aufgelöst, alles Uneindeutige bleibt", wrong.isEmpty,
               wrong.joined(separator: " | "))
        let t0 = Date()
        for _ in 0..<100 { _ = R.resolve("Wir treffen uns morgen um 14 Uhr, nein warte, um 15 Uhr im Studio.") }
        let ms = Date().timeIntervalSince(t0) * 10
        report("Korrektur-Regel: < 1 ms je Diktat", ms < 1, String(format: "%.3f ms", ms))
    }

    static func polishBudget(_ report: Report) async {
        let fake = FakePolishModel()
        fake.delayMs = 1500
        fake.answer = { _ in "egal" }
        var auto = LocalPolisher(engine: .auto, terms: [], aliases: [:], model: fake)
        auto.budgetMs = LocalPolisher.feltBudgetMs
        let raw = "wir treffen uns morgen um 14 Uhr nein warte doch lieber nachmittags im Studio"
        let t0 = Date()
        let r = await auto.polish(raw, mode: .default, rawMode: false)
        let ms = Date().timeIntervalSince(t0) * 1000
        report("Apple Intelligence: 150-ms-Frist im Wartepfad, danach sicher Stufe 0 (Text vollständig)",
               LocalPolisher.feltBudgetMs == 150 && r.tier == .fast && r.guardFallbackReason == "frist" && ms < 300
               && r.text == "wir treffen uns morgen um 14 Uhr nein warte doch lieber nachmittags im Studio",
               String(format: "%.0f ms, %@", ms, r.guardFallbackReason ?? "-"))
        fake.delayMs = 0
    }

    static func idle(_ report: Report) {
        let P = AppController.needsPermissionPoll
        report("Leerlauf: Berechtigungs-Takt nur, solange etwas fehlt (alles erteilt + aktiver Tap → kein Takt)",
               !P(true, true, .active) && P(false, true, .listenOnly) && P(true, nil, .active) && P(true, false, .active)
               && P(true, true, .off), "")
        // Quelltext-Wächter: kein wiederholender Timer mehr im Leerlauf von AppController (nur während Aufnahme/Polling)
        let src = SelfTestRepoRoot.sources.flatMap { try? String(contentsOf: $0.appendingPathComponent("AppController.swift"), encoding: .utf8) } ?? ""
        let timers = src.components(separatedBy: "Timer.scheduledTimer(withTimeInterval:").count - 1
        // Audio-Wächter (Killer-Features) läuft nur während der Aufnahme und wird in `stopWatchdog` beendet
        let watchdogScoped = src.contains("watchdogTimer?.invalidate(); watchdogTimer = nil")
        report("Leerlauf: keine 5-s-Health- und 180-s-Warm-Timer mehr (nur Berechtigungs-Polling bei Bedarf, Aufnahme-Grenze, Audio-Wächter während der Aufnahme)",
               src.isEmpty || (timers == 3 && watchdogScoped && !src.contains("withTimeInterval: 180") && !src.contains("healthTimer")),
               src.isEmpty ? "Quelle nicht lesbar (Binary ohne Repo)" : "\(timers) Timer im Quelltext")
    }
}
