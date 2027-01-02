@testable import SuperWispr
import AppKit
import Foundation
import TellCore
import TellMeetings
import TellClips

/// Vor-Erkennung und stilles Mikrofon: nie Text verlieren, Störungen sofort sichtbar.
@MainActor
enum SpeculationContracts {
    typealias Report = (String, Bool, String) -> Void

    typealias FakeSTT = SpeedFixtures.FakeSTT
    static func audio(_ parts: [(ms: Int, speech: Bool)], speechDb: Float = -20, seed: UInt64 = 7) -> [Int16] {
        SpeedFixtures.audio(parts, speechDb: speechDb, seed: seed)
    }

    static func run(report: Report) async {
        activity(report)
        policy(report)
        await speculation(report)
        await pipelineSpeculated(report)
        audioTruth(report)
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

    /// Treibt `SpeculativeASR` wie die App: Audio wächst, `tick()` alle 100 ms (simuliert, ohne Schlaf)
    static func drive(_ pcm: [Int16], fake: FakeSTT, terms: [String] = [], until end: Int? = nil,
                      settle: Bool = true) async -> (SpeculativeASR, Int) {
        await drive(pcm, terms: terms, until: end, settle: settle, transcribe: { try await fake.run($0, $1) })
    }

    static func drive(_ pcm: [Int16], terms: [String] = [], until end: Int? = nil, settle: Bool = true,
                      transcribe: @escaping SpeculativeASR.Transcribe) async -> (SpeculativeASR, Int) {
        let box = Box()
        var t = 0.0
        let spec = SpeculativeASR(read: { off in off < box.have ? Array(pcm[off..<box.have]) : [] }, ready: { true },
                                  transcribe: transcribe, clock: { t })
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

        // „nicht verstanden“ ist ein Ergebnis: Treffer nur auf demselben Schnitt, nach dem Weitersprechen nicht
        let refused: SpeculativeASR.Transcribe = { _, _ in
            var out = LocalSTT.Output(text: "Спасибо", ms: 1)
            out.reject(.notUnderstood, "fremde Schrift (cyrillic)")
            return out
        }
        let (sh, _) = await drive(a, transcribe: refused)
        let hitH = await sh.take(final: a, terms: [])
        let (si, _) = await drive(b, transcribe: refused)
        let hitI = await si.take(final: b, terms: [])
        report("Vor-Erkennung: „nicht verstanden“ ist ein Treffer, nach dem Weitersprechen nicht",
               hitH?.output.status == .notUnderstood && hitH?.samples == sh.finalCut && hitI == nil, "")

        // g) Abbruch (Esc): kein Ergebnis mehr
        let fg = FakeSTT()
        let (sg, _) = await drive(a, fake: fg)
        sg.cancel()
        let hitG = await sg.take(final: a, terms: [])
        report("Vor-Erkennung: Abbruch verwirft das Ergebnis", hitG == nil, "")
    }

    /// Pipeline mit Vor-Erkennung: keine zweite Erkennung, Wortzeiten bleiben (Ausdruck), Phasen in Reihenfolge;
    /// paralleles Abschließen: private Diktate löschen die WAV erst, wenn sie fertig ist.
    static func pipelineSpeculated(_ report: Report) async {
        let r = PipelineContracts.Rig()
        let calls = FakeSTT()
        var p = r.pipeline(local: { pcm, terms in try await calls.run(pcm, terms) })
        let clock = PhaseClock()
        // `.default`: das Kontext-Chamäleon (Chat ohne Schlusspunkt) ist eigener Test, hier zählt nur die Vor-Erkennung
        var req = DictationRequest(mode: .default, app: nil, ctx: DictationContext(), terms: [], rawMode: true,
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

        // Fremde Schrift aus der Vor-Erkennung: kein zweiter Lauf auf denselben Samples
        let before = calls.calls.count
        var foreign = LocalSTT.Output(text: "Спасибо за внимание", ms: 5)
        foreign.reject(.notUnderstood, "fremde Schrift (cyrillic)")
        p.languages = LanguageSelection("de,en")
        let blocked = await p.run(samples: [Int16](repeating: 0, count: 16_000), req, speculated: foreign)
        report("Pipeline: Vor-Erkennung „nicht verstanden“ gilt, keine zweite Erkennung, Aufnahme bleibt",
               calls.calls.count == before && blocked.kind == .nothingRecognized && blocked.notUnderstood && blocked.recordingKept
               && r.pasted.count == 2, "Läufe \(calls.calls.count - before)")
        // Passt die Schrift zur Wahl beim Loslassen (Profil, geänderte Einstellung), entscheidet der reguläre Durchgang
        p.languages = LanguageSelection("ru")
        let allowed = await p.run(samples: [Int16](repeating: 0, count: 16_000), req, speculated: foreign)
        report("Pipeline: „nicht verstanden“ mit anderer Sprachwahl → normaler Einzeldurchgang",
               calls.calls.count == before + 1 && !allowed.notUnderstood, "Läufe \(calls.calls.count - before)")

        // privat + WAV wird noch abgeschlossen: Löschen wartet auf das Abschließen (sonst bliebe die fertige Datei liegen)
        let r2 = PipelineContracts.Rig()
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

    /// Virtuelle Uhr: Blöcke alle 10 ms mit festem Spitzenwert, Prüftakt 250 ms wie im Betrieb. Zeitpunkt des ersten
    /// Zustands `want` ab `from` (nil = nie bis `until`).
    private static func simulate(_ w: inout AudioWatchdog, from: Double, until: Double, peak: Int16?, want: AudioWatchdog.State) -> Double? {
        var t = from, nextTick = (from / AudioWatchdog.tickInterval).rounded(.up) * AudioWatchdog.tickInterval
        var hit: Double?
        while t <= until + 1e-9 {
            if let peak { w.frame(at: t, peak: peak) }
            if t + 1e-9 >= nextTick { w.tick(at: t); nextTick += AudioWatchdog.tickInterval }
            if hit == nil, w.state == want { hit = t }
            t += 0.01
        }
        return hit
    }

    static func audioTruth(_ report: (String, Bool, String) -> Void) {
        let voice: Int16 = 4_000        // ~ −18 dBFS
        let room: Int16 = 160           // ~ −46 dBFS Raumrauschen (Nachdenken bei gehaltener Taste)

        // 1) erster echter PCM-Block macht das Signet lebendig, vorher ruht es
        var a = AudioWatchdog(start: 0)
        let before = a.state
        a.frame(at: 0.012, peak: voice)
        report("Audio-Wahrheit: Signet ruht bis zum ersten echten PCM-Block, dann sofort lebendig",
               before == .waiting && a.state == .live, "\(before) → \(a.state)")

        // 2) gar keine Frames: „Kein Signal vom Mikrofon“ unter 2,5 s
        var b = AudioWatchdog(start: 0)
        let noFrames = simulate(&b, from: 0, until: 4, peak: nil, want: .noSignal)
        // 3) nur digitale Nullen ab Start (Hardware-Mute, Gain 0): „Mikrofon stumm“ unter 2,5 s, Signet nie lebendig
        var c = AudioWatchdog(start: 0)
        var everLive = false
        var silentAt: Double?
        var t = 0.0
        while t <= 4 {
            c.frame(at: t, peak: 0)
            if Int((t * 100).rounded()) % 25 == 0 { c.tick(at: t) }
            if c.state == .live { everLive = true }
            if silentAt == nil, c.state == .silent { silentAt = t }
            t += 0.01
        }
        report("Audio-Wahrheit: keine Frames → „Kein Signal vom Mikrofon“ < 2,5 s, nur Nullen → „Mikrofon stumm“ < 2,5 s, Signet bleibt ruhig",
               (noFrames ?? 99) < 2.5 && (silentAt ?? 99) < 2.5 && !everLive && b.state.message == "Kein Signal vom Mikrofon"
               && c.state.message == "Mikrofon stumm",
               String(format: "kein Signal nach %.2f s, stumm nach %.2f s", noFrames ?? -1, silentAt ?? -1))

        // 4) mitten in der Aufnahme: Tap friert ein / Nullen kommen → < 2,5 s ab Fehlerbeginn
        var d = AudioWatchdog(start: 0)
        _ = simulate(&d, from: 0, until: 1, peak: voice, want: .live)
        let frozen = simulate(&d, from: 1.01, until: 5, peak: nil, want: .noSignal).map { $0 - 1.0 }
        var e = AudioWatchdog(start: 0)
        _ = simulate(&e, from: 0, until: 1, peak: voice, want: .live)
        let muted = simulate(&e, from: 1.01, until: 5, peak: 0, want: .silent).map { $0 - 1.0 }
        report("Audio-Wahrheit: Störung mitten in der Aufnahme (Tap eingefroren / stummgeschaltet) sichtbar < 2,5 s",
               (frozen ?? 99) < 2.5 && (muted ?? 99) < 2.5 && d.sawFault && e.sawFault,
               String(format: "eingefroren %.2f s, stumm %.2f s", frozen ?? -1, muted ?? -1))

        // 5) Erholung erst nach 0,5 s gültigem Signal, kurzer Knackser reicht nicht
        var f = AudioWatchdog(start: 0)
        _ = simulate(&f, from: 0, until: 2, peak: 0, want: .silent)
        _ = simulate(&f, from: 2.01, until: 2.3, peak: voice, want: .live)
        let stillSilent = f.state == .silent
        _ = simulate(&f, from: 2.31, until: 2.7, peak: voice, want: .live)
        report("Audio-Wahrheit: Erholung erst nach 0,5 s echtem Signal (0,3 s reichen nicht)", stillSilent && f.state == .live, "\(f.state)")

        // 6) Raumrauschen / Nachdenken 6 s lang: nie eine Warnung
        var g = AudioWatchdog(start: 0)
        _ = simulate(&g, from: 0, until: 0.5, peak: voice, want: .live)
        _ = simulate(&g, from: 0.51, until: 6.5, peak: room, want: .silent)
        report("Audio-Wahrheit: leiser Raum (−46 dBFS) 6 s lang → keine Warnung", g.state == .live && !g.sawFault, "\(g.state)")
        report("Audio-Wahrheit: Spitzenwert + −80-dBFS-Schwelle", AudioWatchdog.peak([0, -3, 2]) == 3 && AudioWatchdog.peak([100, -32768]) == Int16.max
               && AudioWatchdog.silentPeak == 3, "\(AudioWatchdog.peak([0, -3, 2]))")
    }
}
